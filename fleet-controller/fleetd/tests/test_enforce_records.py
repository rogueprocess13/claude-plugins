"""The records behind control enforcement (slice E1): the level of a ledger
record, what stands for a ticket, the start record, and the recorder calls
that write and read now.

Hermetic: scratch folders, a fixed clock, no worker, no network.
"""

import fcntl
import hashlib
import json
import os
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _unmanaged_trace  # noqa: E402
import test_decisions as td  # noqa: E402
from fleetd import assurance as a  # noqa: E402
from fleetd import content_id as cid  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import risk_versions as rv  # noqa: E402
from fleetd import enforce  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402

TID = 'TST-7'
NOW = td.START                       # 2026-12-08T10:00:00Z
CLICK = '2026-12-08T10:05:00Z'
LATER = '2026-12-08T10:06:00Z'
MANAGED = a.Deployment(a.TRUSTED, True, True, {}, '')


def enforced():
    return 'enforced'


class _Env:
    """A scratch control root, one ticket folder, a managed recorder."""

    def __init__(self, test, threaded=False, managed=True, **kwargs):
        tmp = tempfile.TemporaryDirectory(prefix='enforce-records-')
        test.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.repos = self.root / 'repos'
        self.tdir = self.repos / f'{TID}--thing'
        self.tdir.mkdir(parents=True)
        (self.tdir / 'simple-fix.md').write_bytes(b'# Simple fix\n')
        self.notes()
        self.lines, self.notices = [], []
        level = enforce.record_level(MANAGED if managed else a.NO_FILE)
        self.rec = f.Recorder(
            self.root / 'ledger', self.root / 'pending.jsonl',
            self.root / 'facts', repos_root=lambda tid: str(self.repos),
            manifest=lambda tid: None,
            notify=lambda tid, text: self.notices.append(text),
            log=self.lines.append, clock=lambda: NOW, threaded=threaded,
            assurance=level, managed=managed, **kwargs)
        if not threaded:
            self.rec.drain_once()

    def notes(self, questions=b'', score=b'simple'):
        (self.tdir / 'notes.md').write_bytes(
            b'# Notes\n\n## Complexity\n\n**Score:** ' + score
            + b'\n\n## Open Questions\n\n' + questions)

    def obs(self, *log):
        return f.gather([f'2026-12-08T00:00:00Z|{line}' for line in log],
                        f.read_notes(TID, str(self.repos)), whole=True,
                        exact=self.rec._managed)

    def records(self):
        found = lg.scan(str(self.root / 'ledger'))
        assert found.error is None, found.error
        return found.records

    def count(self, **want):
        return len([r for r in self.records()
                    if all(r.get(k) == v for k, v in want.items())])

    def plan(self, display=False):
        return cid.compute(TID, 'plan-approval', 'plan-v1',
                           cid.PlanSources(str(self.tdir), cid.PLAN_SIMPLE),
                           display=display)

    def decide(self, answer, epoch=1):
        """A person's decision on the plan as it is now. The request says
        what it showed of the regression risk, as fleetd's does (E4)."""
        ledger = self.rec.ledger
        asked = dc.create_request(
            ledger, TID, 'plan-approval', lambda: self.plan(True),
            'approve-plan', ['approve', 'reject'], ext={
                'epoch': epoch, **rv.ext(self.rec._risks(TID))})
        assert asked.ok, asked
        got = dc.record_decision(
            ledger, asked.record['request'], answer, dict(td.OPERATOR),
            'dashboard', None, asked.record['content_id'],
            asked.record['snapshot']['sha256'], td.allow,
            lambda: self.plan(True), ext={'epoch': epoch})
        assert got.ok, got
        return got.record


# ── The level of a record ───────────────────────────────────────────────────

class Level(unittest.TestCase):

    def test_unmanaged_writes_the_bytes_of_the_base(self):
        """Ledger, head, facts file, notices and health of one fixed run,
        against what the version before this slice wrote."""
        want = json.loads(
            (HERE / 'fixtures' / 'enforce-unmanaged.json').read_text())
        for kwargs in ({}, {'assurance': enforce.record_level(a.NO_FILE),
                            'managed': False}):
            with self.subTest(kwargs=sorted(kwargs)), \
                    tempfile.TemporaryDirectory() as tmp:
                got = _unmanaged_trace.trace(tmp, **kwargs)
                for key in want:
                    self.assertEqual(got[key], want[key], key)
                self.assertEqual(set(got), set(want))

    def test_a_managed_recorder_leaves_only_enforced_records(self):
        env = _Env(self)
        env.rec.first_dispatch(TID, 1, env.obs('META|autonomy|info|auto'))
        self.assertEqual(env.rec.record_spawn_now(TID, 'STEP_4', 2, None), '')
        env.rec.spawned(TID, 'STEP_4', 2)
        env.rec.drain_once()
        self.assertEqual(env.rec.record_start(TID, 1, CLICK, 3, 0), '')
        records = env.records()
        self.assertGreater(len(records), 4)
        self.assertEqual({r['assurance'] for r in records}, {'enforced'})
        self.assertEqual(env.rec.ledger_problem(), '')
        self.assertTrue(env.rec.usable())
        self.assertEqual(env.rec.ledger_since(), records[0]['ts'])
        self.assertTrue(enforce.timestamp_ok(env.rec.ledger_since()))

    def test_t68_a_cooperative_ledger_takes_nothing_more(self):
        env = _Env(self, managed=False)
        before = env.records()
        rec = f.Recorder(
            env.root / 'ledger', env.root / 'p2.jsonl', env.root / 'facts',
            repos_root=lambda tid: str(env.repos), manifest=lambda tid: None,
            clock=lambda: NOW, threaded=False, assurance=enforced,
            managed=True)
        self.assertEqual(rec.ledger_problem(), '')      # not read yet
        self.assertFalse(rec.usable())
        rec.first_dispatch(TID, 1, env.obs('META|autonomy|info|auto'))
        rec.drain_once()
        self.assertEqual(rec.ledger_problem(), 'LEDGER_NOT_ENFORCED')
        self.assertFalse(rec.usable())
        self.assertEqual(rec.record_start(TID, 1, CLICK, 1, 0),
                         'LEDGER_NOT_ENFORCED')
        self.assertEqual(rec.record_spawn_now(TID, 'STEP_4', 1, None),
                         'LEDGER_NOT_ENFORCED')
        self.assertEqual(rec.judge_inputs(TID, 'STEP_4', env.plan(), 9),
                         'FACTS_PENDING')
        self.assertEqual(env.records(), before)

    def other(self, env, name, **kwargs):
        """A later fleetd on the same ledger."""
        rec = f.Recorder(
            env.root / 'ledger', env.root / name, env.root / 'facts',
            repos_root=lambda tid: str(env.repos), manifest=lambda tid: None,
            notify=lambda tid, text: env.notices.append(text),
            log=env.lines.append, clock=lambda: NOW, threaded=False, **kwargs)
        rec.drain_once()
        return rec

    BAD = a.Deployment(a.BAD, True, False, {}, 'FILE_WRITABLE')

    def test_an_enforced_ledger_takes_nothing_lower(self):
        """The file goes bad, or away, and is repaired: the ledger is
        still good."""
        for dep, code in ((self.BAD, 'DEPLOYMENT_NOT_TRUSTED'),
                          (a.NO_FILE, 'LEDGER_IS_ENFORCED')):
            with self.subTest(code=code):
                env = _Env(self)
                env.rec.record_start(TID, 1, CLICK, 1, 0)
                before = env.records()
                low = self.other(env, 'p2', managed=dep.managed,
                                 assurance=enforce.record_level(dep),
                                 untrusted=dep.state == a.BAD)
                low.reaped(TID, 'STEP_4', 2,
                           env.obs('META|autonomy|info|auto'))
                low.drain_once()
                self.assertEqual(env.records(), before)
                self.assertEqual(low.ledger_problem(), code)
                self.assertFalse(low.usable())
                # Seen by a person: health, the dashboard, one notice.
                health = low.health()
                self.assertEqual((health['state'], health['fault']),
                                 ('fault', code))
                self.assertGreater(health['pending'], 0)
                self.assertEqual(len(env.notices), 1)
                self.assertIn(code, env.notices[0])
                self.assertIn('lost at its next restart', env.notices[0])
                good = self.other(env, 'p3', managed=True,
                                  assurance=enforced)
                self.assertEqual(good.ledger_problem(), '')
                self.assertTrue(good.usable())

    def test_an_untrusted_file_begins_no_ledger(self):
        env = _Env(self)
        for path in (env.root / 'ledger').rglob('*'):
            if path.is_file():
                path.unlink()
        (env.root / 'ledger.head.json').unlink()
        before = sorted(env.root.rglob('*'))
        rec = self.other(env, 'p2', untrusted=True)
        rec.first_dispatch(TID, 1, env.obs('META|autonomy|info|auto'))
        rec.drain_once()
        self.assertFalse((env.root / 'ledger' / lg.FIRST_FILE).exists())
        self.assertEqual(
            [p for p in sorted(env.root.rglob('*'))
             if p not in before and 'facts' not in str(p)], [])
        self.assertEqual(rec.ledger_problem(), 'DEPLOYMENT_NOT_TRUSTED')
        self.assertFalse(rec.usable())
        self.assertEqual(rec.health()['fault'], 'DEPLOYMENT_NOT_TRUSTED')
        self.assertEqual(len(env.notices), 1)

    def test_an_untrusted_file_goes_on_with_a_cooperative_ledger(self):
        env = _Env(self, managed=False)
        rec = self.other(env, 'p2', untrusted=True)
        rec.first_dispatch(TID, 1, env.obs('META|autonomy|info|auto'))
        before = len(env.records())
        rec.drain_once()
        self.assertGreater(len(env.records()), before)
        self.assertEqual(rec.ledger_problem(), '')

    def test_a_fault_that_passes_heals_with_no_job_queued(self):
        """Met on the main thread, by a write or by a read."""
        for call in (
                lambda env: env.rec.record_start(TID, 1, CLICK, 1, 0),
                lambda env: env.rec.judge_inputs(TID, 'STEP_4', env.plan(), 9)):
            env = _Env(self)
            rec = env.rec
            rec.drain_once()
            lock = env.root / 'ledger' / '.lock'
            lock.unlink()
            lock.mkdir()
            self.assertNotIsInstance(call(env), enforce.Inputs)
            self.assertEqual(rec.ledger_problem(), 'LEDGER_LOCK_UNUSABLE')
            # Healed by the drain alone: usable() is not asked before.
            self.assertEqual(rec.state, 'fault')
            lock.rmdir()
            self.assertFalse(rec._jobs)
            # The notice is the drain's: it can take 30 seconds.
            self.assertEqual(env.notices, [])
            rec.drain_once()
            rec.drain_once()
            self.assertEqual(len(env.notices), 1)
            self.assertIn('No worker starts', env.notices[0])
            self.assertNotIn('Nothing waits', env.notices[0])
            later = time.monotonic() + lg.REOPEN_MAX_SECS
            rec.ledger._monotonic = lambda later=later: later
            rec.drain_once()
            self.assertTrue(rec.usable())
            self.assertEqual(rec.record_start(TID, 1, CLICK, 1, 0), '')

    def test_usable_sees_a_fault_another_caller_met(self):
        env = _Env(self)
        env.rec.ledger.fault = 'LEDGER_LOCK_UNUSABLE'
        self.assertFalse(env.rec.usable())
        self.assertEqual(env.rec.state, 'fault')

    def test_a_fault_is_named(self):
        env = _Env(self)
        ledger_file = env.root / 'ledger' / lg.FIRST_FILE
        ledger_file.write_text('not a record\n')
        self.assertNotEqual(env.rec.record_start(TID, 1, CLICK, 1, 0), '')
        self.assertNotEqual(env.rec.ledger_problem(), '')
        self.assertFalse(env.rec.usable())


# ── decisions.py: ext, and what stands ──────────────────────────────────────

class Decisions(td.Base):

    def setUp(self):
        super().setUp()
        self.ledger = lg.Ledger(self.root, clock=self.clock,
                                log=self.logs.append, assurance=enforced)

    def ask(self, answer, epoch=1, decision_ext=None, **kwargs):
        request = self.asked(
            ext=None if epoch is None else {'epoch': epoch}, **kwargs)
        return self.decide(request, answer, ext=decision_ext)

    def policy(self, epoch=1, answer='allow'):
        got = dc.record_policy(self.ledger, td.TICKET, td.TYPE,
                               self.compute(), 'entry-gate', answer=answer,
                               ext={'epoch': epoch})
        self.assertTrue(got.ok, got)
        return got.record

    def revoke(self, record):
        result = self.ledger.append('revoke', {
            'decision_seq': record['seq'], 'reason': 'mistake',
            'operator': dict(td.OPERATOR), 'channel': 'terminal'})
        self.assertTrue(result.ok, (result.code, result.detail))

    def now(self):
        return self.compute()().content_id

    def stand(self, epoch=1, content_id='now'):
        got = dc.standing(self.ledger, td.TICKET, epoch,
                          self.now() if content_id == 'now' else content_id)
        self.assertEqual(got.code, 'OK')
        return got

    def found(self, answer='approve'):
        return dc.find_decision(self.ledger, td.TICKET, td.TYPE, 'plan-v1',
                                self.now(), answer, minimum='enforced')

    def test_ext_is_kept_and_checked(self):
        request = self.asked(ext={'epoch': 3})
        self.assertEqual(request['ext']['epoch'], 3)
        self.assertIn(lg.BLOBS_KEY, request['ext'])
        for bad in ('x', [], 1):
            self.assertEqual(self.request(ext=bad).code, dc.BAD_ARGUMENT)
            self.assertEqual(self.decide(request, ext=bad).code,
                             dc.BAD_ARGUMENT)
        got = self.decide(request, ext={'epoch': 3, 'text': 'fine'})
        self.assertEqual(got.record['ext'], {'epoch': 3, 'text': 'fine'})

    def test_a_second_text_is_never_taken_for_the_first(self):
        request = self.asked()
        first = self.decide(request, ext={'text': 'one'})
        again = self.decide(request, ext={'text': 'one', 'epoch': 1})
        self.assertTrue(again.ok and again.duplicate)
        self.assertEqual(again.record['seq'], first.record['seq'])
        for ext in ({'text': 'two'}, {'text': ''}, {}, None):
            self.assertEqual(self.decide(request, ext=ext).code,
                             dc.REQUEST_USED)

    def test_no_text_and_an_empty_text_are_one(self):
        request = self.asked()
        self.assertTrue(self.decide(request).ok)
        self.assertTrue(self.decide(request, ext={'text': ''}).duplicate)

    def test_nothing_stands(self):
        self.assertEqual(self.stand()[1:], ('none', '', '', 'none', None))

    def test_a_yes_stands_for_its_run_and_its_plan(self):
        record = self.ask('approve').record
        self.assertEqual(self.stand()[1:],
                         ('yes', 'this', 'same', 'none', record))
        self.assertEqual(self.stand(epoch=2)[1:4], ('yes', 'earlier', 'same'))
        self.write('simple-fix.md', td.SIMPLE + b'more\n')
        self.assertEqual(self.stand()[1:4], ('yes', 'this', 'changed'))
        self.assertEqual(self.stand(content_id=None).plan, 'changed')

    def test_the_decisions_own_run_comes_first(self):
        self.ask('approve', epoch=1, decision_ext={'epoch': 2})
        self.assertEqual(self.stand(epoch=2).run, 'this')
        self.assertEqual(self.stand(epoch=1).run, 'earlier')

    def test_a_decision_without_a_run_is_of_an_earlier_one(self):
        self.ask('approve', epoch=None)
        self.assertEqual(self.stand().run, 'earlier')

    def test_a_no_of_run_one_stands_in_run_two(self):
        self.ask('reject')
        self.assertEqual(self.stand(epoch=2)[1:3], ('no', 'earlier'))

    def test_a_later_no_for_another_plan_stands(self):
        """Yes for A, no for B, the files back to A."""
        self.ask('approve')
        self.write('simple-fix.md', td.SIMPLE + b'more\n')
        self.ask('reject')
        self.write('simple-fix.md', td.SIMPLE)
        self.assertEqual(self.stand().person, 'no')
        self.assertFalse(self.found().ok)

    def test_t10_only_the_exact_plan_is_approved(self):
        self.ask('approve')
        self.assertTrue(self.found().ok)
        self.write('simple-fix.md', td.SIMPLE + b'more\n')
        self.assertFalse(self.found().ok)
        self.assertEqual(self.stand().plan, 'changed')

    def test_t11_a_cooperative_yes_is_nothing_and_a_no_stays(self):
        low = lg.Ledger(self.root, clock=self.clock, log=self.logs.append)
        high, self.ledger = self.ledger, low
        self.ask('approve')
        self.ledger = high
        self.assertFalse(self.found().ok)
        self.assertEqual(self.stand()[1:4], ('none', '', ''))
        self.ledger = low
        self.write('simple-fix.md', td.SIMPLE + b'more\n')
        self.ask('reject')
        self.ledger = high
        self.assertEqual(self.stand().person, 'no')

    def test_t12_a_revoked_yes_is_nothing_and_a_revoked_no_stays(self):
        yes = self.ask('approve').record
        self.revoke(yes)
        self.assertFalse(self.found().ok)
        self.assertEqual(self.stand()[1:], ('none', '', '', 'none', None))
        self.write('simple-fix.md', td.SIMPLE + b'more\n')
        no = self.ask('reject').record
        self.revoke(no)
        self.assertEqual(self.stand().person, 'no')

    def test_a_yes_that_does_not_count_hides_no_no(self):
        for kind in ('cooperative', 'revoked'):
            with self.subTest(kind=kind):
                no = self.ask('reject').record
                if kind == 'cooperative':
                    self.ledger._assurance = lambda: 'cooperative'
                yes = self.ask('approve').record
                self.ledger._assurance = enforced
                if kind == 'revoked':
                    self.revoke(yes)
                got = self.stand()
                self.assertEqual((got.person, got.record['seq']),
                                 ('no', no['seq']))

    def test_a_yes_that_does_not_count_brings_no_yes_back(self):
        self.ask('reject')
        self.ask('approve')
        self.ledger._assurance = lambda: 'cooperative'
        self.ask('approve')
        self.ledger._assurance = enforced
        self.assertEqual(self.stand()[1:], ('none', '', '', 'none', None))

    def test_another_answer_is_never_a_yes(self):
        request = self.asked(options=['approve', 'reject', 'later'])
        self.decide(request, 'later')
        self.assertEqual(self.stand().person, 'none')

    def test_an_earlier_yes_never_comes_back(self):
        self.ask('approve')
        self.write('simple-fix.md', td.SIMPLE + b'more\n')
        second = self.ask('approve').record
        self.revoke(second)
        self.write('simple-fix.md', td.SIMPLE)
        self.assertEqual(self.stand().person, 'none')

    def test_untied(self):
        self.ask('approve')
        with mock.patch.object(dc, '_tied', lambda *_: False):
            self.assertEqual(self.stand()[1:4], ('untied', 'this', 'same'))

    def test_a_policy_record_is_seen_behind_a_persons_decision(self):
        self.ask('approve')
        self.write('simple-fix.md', td.SIMPLE + b'more\n')
        self.policy()
        got = self.stand()
        self.assertEqual((got.person, got.plan, got.policy),
                         ('yes', 'changed', 'same'))
        self.assertEqual(self.stand(epoch=2).policy, 'none')
        self.write('simple-fix.md', td.SIMPLE)
        self.assertEqual(self.stand().policy, 'changed')

    def test_a_revoked_policy_record_is_nothing(self):
        record = self.policy()
        self.assertEqual(self.stand().policy, 'same')
        self.revoke(record)
        self.assertEqual(self.stand().policy, 'none')

    def test_a_busy_or_broken_ledger_gives_no_answer(self):
        self.ask('approve')
        for code, want in ((lg.LEDGER_BUSY, 'LEDGER_BUSY'),
                           (lg.LEDGER_WRITE_FAILED, 'LEDGER_UNAVAILABLE')):
            with mock.patch.object(self.ledger, 'run_locked',
                                   lambda action, code=code: lg.Result(code)):
                got = dc.standing(self.ledger, td.TICKET, 1, self.now())
            self.assertEqual(tuple(got), (want, '', '', '', '', None))


# ── content_id.py ───────────────────────────────────────────────────────────

class Content(unittest.TestCase):

    LINE = b'- [needs-human] Which store?'
    SECTION = b'## Open Questions\n\n- [needs-human] Which store?\n'

    def compute(self, **over):
        fields = {'ticket_dir': '/nonexistent',
                  'question': hashlib.sha256(self.LINE).hexdigest(),
                  'text': self.LINE, 'section': self.SECTION, **over}
        return cid.compute(TID, 'open-question-answer', 'question-v1',
                           cid.QuestionSource(**fields))

    def test_given_text_is_the_same_content_as_the_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, 'notes.md').write_bytes(b'# N\n\n' + self.SECTION)
            read = self.compute(ticket_dir=tmp, text=None, section=None)
        given = self.compute()
        self.assertTrue(read.ok, read)
        self.assertEqual(given.content_id, read.content_id)
        self.assertEqual(given.content, read.content)
        self.assertEqual(given.blobs, read.blobs)
        self.assertEqual(given.display, read.display)

    def test_given_text_reads_no_file_so_content_changed_cannot_find_one(
            self):
        with mock.patch.object(cid, '_notes_of',
                               side_effect=AssertionError('read a file')):
            self.assertTrue(self.compute().ok)

    def test_half_given_or_a_wrong_hash_is_refused(self):
        for over in ({'text': None}, {'section': None}, {'text': b'other'},
                     {'text': 'str'}):
            with self.subTest(over=over):
                self.assertFalse(self.compute(**over).ok)

    def test_the_display_size_without_the_display(self):
        for notes in (None, b'', td.NOTES, b'# Only\n',
                      b'intro\n## A\nx\n## Session Log\ny\n## Review Notes\n'
                      b'z\n'):
            for plan in (td.SIMPLE, b'', b'x', b'x' * 9000):
                with self.subTest(notes=notes, plan=len(plan)), \
                        tempfile.TemporaryDirectory() as tmp:
                    Path(tmp, 'simple-fix.md').write_bytes(plan)
                    if notes is not None:
                        Path(tmp, 'notes.md').write_bytes(notes)
                    shown, not_shown = (cid.compute(
                        TID, 'plan-approval', 'plan-v1',
                        cid.PlanSources(tmp, cid.PLAN_SIMPLE), display=d)
                        for d in (True, False))
                    self.assertEqual(shown.ok, not_shown.ok)
                    self.assertEqual(
                        cid.plan_display_size(not_shown),
                        len(shown.display) if shown.ok else None)


# ── Questions with no text ──────────────────────────────────────────────────

class EmptyQuestion(unittest.TestCase):

    def test_an_open_bullet_with_no_text(self):
        bullets = [(f.OPEN, ''), (f.RELEASED, '')]
        self.assertEqual(f.match_questions({}, bullets)[0],
                         f.match_questions({}, [])[0])
        notes = (b'## Open Questions\n- [needs-human]\n- one\n'
                 b'- [needs-human] \n')
        (_, first), (_, second) = f.read_questions(notes, exact=True)
        self.assertNotEqual(first, second)
        for text in (first, second):
            self.assertIn(f.EMPTY_QUESTION, text)

    def test_only_a_managed_recorder_keeps_it(self):
        for managed, want in ((True, 1), (False, 0)):
            env = _Env(self, managed=managed)
            env.notes(b'- [needs-human]\n')
            for _ in range(2):      # seen twice, still one key
                env.rec.gate(TID, 'entry-gate', 1, 1, 'STEP_2_5', env.obs())
                env.rec.drain_once()
            facts = env.rec.index.tickets[TID]
            self.assertEqual(len(facts.questions), want)


# ── The start record ────────────────────────────────────────────────────────

class StartRecord(unittest.TestCase):

    EXT = {'ticket': TID, 'epoch': 1, 'generation': 3, 'by': 'person',
           'entry': CLICK, 'log_lines': 0}

    def test_shape(self):
        self.assertIn(f.TOPIC_START, f.NOTE_TOPICS)
        ok = f.NOTE_CHECKS[f.TOPIC_START]
        self.assertTrue(ok(self.EXT))
        self.assertTrue(ok({**self.EXT, 'generation': None}))
        for key, bad in (('ticket', 'x y'), ('epoch', 0), ('epoch', True),
                         ('generation', 'x'), ('by', ''), ('by', 'policy'),
                         ('entry', '2026-12-08'), ('log_lines', -1),
                         ('log_lines', None), ('more', 1)):
            with self.subTest(key=key, bad=bad):
                self.assertFalse(ok({**self.EXT, key: bad}))
        for key in self.EXT:
            self.assertFalse(ok({k: v for k, v in self.EXT.items()
                                 if k != key}))
        self.assertFalse(ok(None))

    def test_it_begins_a_run_and_a_rebuild_gives_the_same(self):
        env = _Env(self)
        rec = env.rec
        self.assertIsNone(rec.start_of(TID))
        self.assertEqual(rec.record_start(TID, 1, CLICK, 3, 12), '')
        got = rec.start_of(TID)
        self.assertEqual({k: got[k] for k in self.EXT},
                         {**self.EXT, 'log_lines': 12})
        self.assertEqual(got['seq'], env.records()[-1]['seq'])
        # This process's own record: the next pass reads no ledger for it.
        self.assertIn(got['seq'], rec._own_seqs)
        self.assertIn(got['seq'], rec._dc_own)
        self.assertEqual(rec.epoch_of(TID), 1)
        index = f.FactsIndex()
        for record in env.records():
            index.add(record)
        self.assertEqual(index.starts[TID], got)
        self.assertEqual(index.tickets[TID].epoch, 1)

    def test_one_entry_makes_one_record(self):
        env = _Env(self)
        for _ in range(2):
            self.assertEqual(env.rec.record_start(TID, 1, CLICK, 3, 0), '')
        self.assertEqual(env.count(topic=f.TOPIC_START), 1)
        self.assertEqual(env.rec.record_start(TID, 1, LATER, 3, 5), '')
        self.assertEqual(env.count(topic=f.TOPIC_START), 2)

    def test_one_entry_makes_one_record_after_an_unknown_outcome(self):
        env = _Env(self)
        real = env.rec.ledger.append_locked

        def lost(*args, **kwargs):
            self.assertEqual(real(*args, **kwargs).code, 'OK')
            return lg.Result(lg.LEDGER_OUTCOME_UNKNOWN)
        with mock.patch.object(env.rec.ledger, 'append_locked', lost):
            self.assertEqual(env.rec.record_start(TID, 1, CLICK, 3, 0),
                             lg.LEDGER_OUTCOME_UNKNOWN)
        self.assertIsNone(env.rec.start_of(TID))
        self.assertEqual(env.rec.record_start(TID, 1, CLICK, 3, 0), '')
        self.assertEqual(env.count(topic=f.TOPIC_START), 1)
        self.assertEqual(env.rec.start_of(TID)['epoch'], 1)

    def test_it_never_goes_before_the_end_of_the_last_run(self):
        """Another process holds the ledger's lock while the `done` of run
        1 waits. A rebuild must not count the STEP_4 of run 1 in run 2."""
        env = _Env(self)
        rec = env.rec
        rec.record_start(TID, 1, CLICK, 1, 0)
        rec.record_spawn_now(TID, 'STEP_4', 5, None)
        rec.terminal(TID, 6, 'done')
        fd = os.open(str(env.root / 'ledger' / '.lock'), os.O_RDWR)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            self.assertFalse(rec.settle(TID, timeout=0.1))
            self.assertEqual(
                rec.record_start(TID, 2, LATER, 6, 0, timeout=0.1),
                lg.LEDGER_BUSY)
        except BaseException:
            os.close(fd)
            raise
        # Released in the middle of the next call.
        timer = threading.Timer(0.8, os.close, (fd,))
        timer.start()
        self.addCleanup(timer.join)
        self.assertEqual(rec.record_start(TID, 2, LATER, 6, 0), '')
        topics = [r.get('topic') for r in env.records()]
        self.assertLess(topics.index(f.TOPIC_TERMINAL),
                        len(topics) - 1 - topics[::-1].index(f.TOPIC_START))
        index = f.FactsIndex()
        for record in env.records():
            index.add(record)
        for found in (rec.index, index):
            self.assertEqual(found.tickets[TID].epoch, 2)
            self.assertIsNone(found.step_of_run(TID, 'STEP_4'))

    def test_a_write_waits_for_every_kind_of_the_ticket_only(self):
        for job, code in (
                (f.Job('spawn', TID, {}, spawn=('STEP_1', 1)),
                 lg.LEDGER_BUSY),
                (f.Job('note', '', {'topic': f.TOPIC_GAP,
                                    'ext': {'ticket': TID}}),
                 lg.LEDGER_BUSY),
                (f.Job('note', 'TST-8', {'topic': f.TOPIC_GAP,
                                         'ext': {}}), '')):
            env = _Env(self)
            env.rec._queue_job(job)
            with mock.patch.object(env.rec, '_append',
                                   lambda job: 'retry'):
                self.assertEqual(env.rec.record_start(TID, 1, CLICK, 1, 0,
                                                      timeout=0.1), code)
                self.assertEqual(env.rec.settle(TID, timeout=0.1), not code)

    def test_no_record_goes_behind_one_that_was_dropped(self):
        """An intent or a record lost in the settle step: a person's
        decision, and fleetd's own record, are not written then, and the
        answer is LEDGER_BUSY. The lost one is another ticket's, so only
        the lost count stops the write, not a record that still waits."""
        def boom(*_args):
            raise OSError('no room')

        def a_job(rec):
            rec._queue_job(f.Job('note', 'TST-8', {'topic': f.TOPIC_GAP,
                                                   'ext': {}}))
            return mock.patch.object(rec, '_append_note', boom)

        def an_intent(rec):
            rec._submit({'k': 'terminal', 'tid': 'TST-8', 'gen': 1,
                         'outcome': 'done'})
            return mock.patch.object(rec, '_apply', boom)

        for name, lose, count in (('record', a_job, 'append_errors'),
                                  ('intent', an_intent, 'apply_errors')):
            with self.subTest(lost=name):
                env = _Env(self)
                rec = env.rec
                wrote = []

                def write(wrote=wrote, rec=rec):
                    wrote.append(1)
                    return rec.ledger.append('note', {'topic': f.TOPIC_GAP},
                                             {'ticket': TID})
                before = len(env.records())
                with lose(rec):
                    self.assertEqual(rec.decide(TID, write, timeout=0.5),
                                     lg.LEDGER_BUSY)
                self.assertEqual(rec.counts[count], 1)
                self.assertEqual(wrote, [])
                self.assertEqual(len(env.records()), before)
                self.assertFalse(rec._waits(TID))
                with lose(rec):
                    self.assertEqual(
                        rec.record_start(TID, 1, CLICK, 1, 0, timeout=0.5),
                        lg.LEDGER_BUSY)
                self.assertIsNone(rec.start_of(TID))
                # Nothing is lost at the next try: it is written.
                self.assertEqual(rec.decide(TID, write, timeout=0.5), '')
                self.assertEqual(wrote, [1])
                self.assertEqual(len(env.records()), before + 1)

    def test_a_ledger_that_cannot_be_written_is_not_tried_all_the_time(self):
        for code, low, high in ((lg.LEDGER_WRITE_FAILED, 2, 6),
                                (lg.LEDGER_BUSY, 10, 10 ** 6)):
            env = _Env(self)
            env.rec._queue_job(f.Job('note', TID, {'topic': f.TOPIC_GAP,
                                                   'ext': {}}))
            tries = []

            def append(*_args, code=code, tries=tries):
                tries.append(1)
                return lg.Result(code)
            with mock.patch.object(env.rec.ledger, 'append', append):
                self.assertEqual(env.rec.record_start(
                    TID, 1, CLICK, 1, 0, timeout=1.0), lg.LEDGER_BUSY)
            self.assertTrue(low <= len(tries) <= high, (code, len(tries)))

    def test_bad_arguments_write_nothing(self):
        env = _Env(self)
        self.assertEqual(env.rec.record_start(TID, 2, CLICK, 3, 0), '')
        before = len(env.records())
        for args in ((TID, 1, LATER, 3, 0), (TID, 0, LATER, 3, 0),
                     (TID, 2, 'now', 3, 0), (TID, 2, LATER, 3, -1)):
            self.assertEqual(env.rec.record_start(*args), dc.BAD_ARGUMENT)
        self.assertEqual(len(env.records()), before)

    def test_a_busy_ledger_is_tried_again_until_the_limit(self):
        env = _Env(self)
        real = env.rec.ledger.run_locked
        calls = []

        def busy(action, times):
            calls.append(1)
            return (lg.Result(lg.LEDGER_BUSY) if len(calls) <= times
                    else real(action))
        with mock.patch.object(env.rec.ledger, 'run_locked',
                               lambda action: busy(action, 2)):
            self.assertEqual(env.rec.record_start(TID, 1, CLICK, 3, 0), '')
        calls.clear()
        with mock.patch.object(env.rec.ledger, 'run_locked',
                               lambda action: busy(action, 10 ** 9)):
            began = time.monotonic()
            self.assertEqual(env.rec.record_start(TID, 1, LATER, 3, 0,
                                                  timeout=0.2),
                             lg.LEDGER_BUSY)
            self.assertLess(time.monotonic() - began, 3)

    def test_a_new_ledger_begins_when_it_is_opened(self):
        """Its first record is there at once: a click made after it is new,
        with no restart in between."""
        since = _Env(self).rec.ledger_since()
        self.assertTrue(enforce.timestamp_ok(since), since)

    def test_a_dispatch_after_it_does_not_step_the_run_again(self):
        """After `done` an unmanaged dispatch begins the next run itself.
        Managed, only the start record does: a merge that still waits then
        goes on in the run that is over."""
        for start in (True, False):
            env = _Env(self)
            rec = env.rec
            rec.record_start(TID, 1, CLICK, 1, 0)
            rec.first_dispatch(TID, 1, env.obs('META|autonomy|info|auto'))
            rec.terminal(TID, 2, 'done')
            self.assertTrue(rec.settle(TID))
            self.assertTrue(rec.run_done(TID))
            if start:
                self.assertEqual(rec.record_start(TID, 2, LATER, 3, 0), '')
                self.assertFalse(rec.run_done(TID))
            rec.first_dispatch(TID, 3, env.obs('META|autonomy|info|auto'))
            self.assertTrue(rec.settle(TID))
            self.assertEqual(rec.epoch_of(TID), 2 if start else 1)
            self.assertEqual(rec.run_done(TID), not start)


# ── Spawn records and the inputs of the rule ────────────────────────────────

class SpawnAndJudge(unittest.TestCase):

    def test_a_spawn_record_before_the_fork_is_not_written_twice(self):
        env = _Env(self)
        rec = env.rec
        rec.record_start(TID, 1, CLICK, 1, 0)
        plan_id = env.plan().content_id
        for _ in range(2):
            self.assertEqual(
                rec.record_spawn_now(TID, 'STEP_4', 2, plan_id), '')
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        spawns = [r for r in env.records() if r.get('type') == 'phase-spawn']
        self.assertEqual(len(spawns), 1)
        self.assertEqual(spawns[0]['ext']['epoch'], 1)
        self.assertEqual(spawns[0]['generation'], 2)
        self.assertEqual(rec.index.step_of_run(TID, 'STEP_4'),
                         spawns[0]['seq'])

    def test_a_step_record_counts_for_its_run_only(self):
        env = _Env(self)
        rec = env.rec
        rec.record_start(TID, 1, CLICK, 1, 0)
        rec.record_spawn_now(TID, 'STEP_4', 2, None)
        rec.record_spawn_now(TID, 'STEP_4:inspector', 3, None)
        rec.record_spawn_now(TID, 'STEP_5', 4, None)
        self.assertEqual(set(rec.index.step_seq), {(TID, 'STEP_4')})
        rec.terminal(TID, 4, 'done')
        rec.settle(TID)
        rec.record_start(TID, 2, LATER, 5, 0)
        self.assertIsNone(rec.index.step_of_run(TID, 'STEP_4'))
        rec.record_spawn_now(TID, 'STEP_4', 6, None)
        self.assertIsNotNone(rec.index.step_of_run(TID, 'STEP_4'))

    def test_a_late_record_stands_for_nothing(self):
        index = f.FactsIndex()
        record = {'kind': 'policy', 'type': 'phase-spawn', 'ticket': TID,
                  'seq': 5, 'generation': 2, 'answer': 'allow',
                  'content': {'position': 'STEP_4', 'ticket': TID,
                              'plan_id': None}}
        index.add({**record, 'ext': {'late': True}})
        self.assertIsNone(index.step_of_run(TID, 'STEP_4'))
        index.add({**record, 'ext': {}})
        self.assertEqual(index.step_of_run(TID, 'STEP_4'), 5)

    def ready(self, mode='semi-auto', score=b'complex'):
        env = _Env(self)
        env.notes(score=score)
        env.rec.record_start(TID, 1, CLICK, 1, 0)
        env.rec.gate(TID, 'entry-gate', 1, 1, 'STEP_2_5',
                     env.obs(f'META|autonomy|info|{mode}'))
        self.assertTrue(env.rec.settle(TID))
        return env

    def judge(self, env, step='STEP_4', plan=None):
        got = env.rec.judge_inputs(TID, step, plan or env.plan(), 9)
        self.assertIsInstance(got, enforce.Inputs)
        return got, enforce.judge(got)

    def test_inputs_from_a_yes_to_a_no(self):
        env = self.ready()
        got, answer = self.judge(env)
        self.assertEqual(got, enforce.Inputs(
            'STEP_4', 'semi-auto', 'complex', 'none', 'none', '', '', 'none',
            'ok', False, False, False, 'none'))
        self.assertEqual(answer, ('hold', 'approval-missing'))
        env.decide('approve')
        got, answer = self.judge(env)
        self.assertEqual((got.person, got.person_run, got.person_plan),
                         ('yes', 'this', 'same'))
        self.assertEqual(answer.kind, 'spawn')
        self.assertEqual(env.rec.record_spawn_now(
            TID, 'STEP_4', 2, env.plan().content_id), '')
        got, answer = self.judge(env, 'STEP_5')
        self.assertEqual((got.step4, got.no_after, answer.kind),
                         (True, False, 'spawn'))
        (env.tdir / 'simple-fix.md').write_bytes(b'# Other plan\n')
        self.assertEqual(self.judge(env)[1], ('hold', 'approval-stale'))
        env.decide('reject')
        got, answer = self.judge(env, 'STEP_5:record')
        self.assertEqual((got.step, got.no_after, got.reconciled),
                         ('STEP_5', True, False))
        self.assertEqual(answer, ('back', 'STEP_3_5'))
        env.rec.record_spawn_now(TID, 'STEP_3_5', 3, None,
                                 seen=env.rec.ledger.seq)
        got, answer = self.judge(env)
        self.assertEqual((got.reconciled, got.unread), (True, 'again'))
        self.assertEqual(answer, ('back', 'STEP_3_5'))
        env.rec.reconcile_finished(TID, 3)
        got, answer = self.judge(env)
        self.assertEqual((got.reconciled, got.unread), (True, 'none'))
        self.assertEqual(answer, ('hold', 'approval-rejected'))

    def test_unread_is_asked_of_the_run(self):
        env = self.ready()
        rec = env.rec
        env.decide('reject')
        rec.record_spawn_now(TID, 'STEP_3_5', 3, None, seen=rec.ledger.seq)
        self.assertEqual(self.judge(env)[0].unread, 'again')
        rec.terminal(TID, 3, 'done')
        self.assertTrue(rec.settle(TID))
        self.assertEqual(rec.record_start(
            TID, 2, '2026-12-12T00:00:00Z', 4, 0), '')
        got, answer = self.judge(env)
        self.assertEqual((got.unread, answer),
                         ('none', ('hold', 'approval-rejected')))

    def test_a_step_before_the_no_is_not_after_it(self):
        env = self.ready()
        rec = env.rec
        rec.record_spawn_now(TID, 'STEP_3_5', 2, None)
        env.decide('reject')
        self.assertFalse(self.judge(env)[0].reconciled)
        rec.record_spawn_now(TID, 'STEP_4', 3, None)
        got, answer = self.judge(env, 'STEP_5')
        self.assertEqual((got.step4, got.no_after, answer.kind),
                         (True, False, 'spawn'))

    def test_t92_a_complex_ticket_in_auto_asks_nobody(self):
        env = self.ready(mode='auto')
        got, answer = self.judge(env)
        self.assertEqual((got.mode, got.cls), ('auto', 'complex'))
        self.assertEqual(answer.kind, 'policy')

    def test_the_plan_now(self):
        env = self.ready()
        self.assertEqual(
            env.rec.judge_inputs(TID, 'STEP_4', None, 9).plan, 'unreadable')
        (env.tdir / 'simple-fix.md').unlink()
        self.assertEqual(self.judge(env)[0].plan, 'unreadable')
        (env.tdir / 'simple-fix.md').write_bytes(b'x\n' * 2000)
        env.decide('approve')
        with mock.patch.object(cid, 'DISPLAY_LIMIT', 1000):
            got, answer = self.judge(env)
        self.assertEqual((got.plan, got.person_plan, answer.kind),
                         ('too-large', 'same', 'spawn'))

    def test_a_ledger_that_cannot_be_asked_waits(self):
        env = self.ready()
        with mock.patch.object(env.rec.ledger, 'run_locked',
                               lambda action: lg.Result(lg.LEDGER_BUSY)):
            self.assertEqual(
                env.rec.judge_inputs(TID, 'STEP_4', env.plan(), 9),
                'FACTS_PENDING')
        for step in (None, 5):
            self.assertEqual(env.rec.judge_inputs(TID, step, env.plan(), 9),
                             'FACTS_PENDING')

    def test_open_of(self):
        env = self.ready()
        rec = env.rec
        question = b'- [needs-human] Which store?\n'
        self.assertEqual(rec.open_of(TID), 'none')
        # In the notes only: no boundary has seen it yet.
        env.notes(question)
        before = len(env.records())
        self.assertEqual(rec.open_of(TID), 'some')
        self.assertEqual(len(env.records()), before)
        env.notes(b'- [needs-human]\n')
        self.assertEqual(rec.open_of(TID), 'some')
        # In the facts only: the worker took the bullet out.
        env.notes(question)
        rec.gate(TID, 'entry-gate', 1, 1, 'STEP_2_5', env.obs())
        rec.settle(TID)
        env.notes()
        self.assertEqual(rec.open_of(TID), 'some')
        # Released: the same text is closed, another text is not.
        with rec._lock:
            for entry in rec.index.tickets[TID].questions.values():
                entry['state'] = f.RELEASED
        self.assertEqual(rec.open_of(TID), 'none')
        env.notes(question)
        self.assertEqual(rec.open_of(TID), 'none')
        env.notes(question + b'- [needs-human] And which port?\n')
        self.assertEqual(rec.open_of(TID), 'some')
        (env.tdir / 'notes.md').unlink()
        (env.tdir / 'notes.md').mkdir()
        self.assertEqual(rec.open_of(TID), 'unknown')


# ── settle, with the real thread ────────────────────────────────────────────

class Settle(unittest.TestCase):

    def wait(self, check):
        limit = time.monotonic() + 10
        while not check():
            self.assertLess(time.monotonic(), limit, 'never happened')
            time.sleep(0.01)

    def env(self, **kwargs):
        env = _Env(self, threaded=True, **kwargs)
        self.addCleanup(env.rec.stop)
        env.rec.start()
        self.wait(env.rec.usable)
        return env

    def test_a_read_that_never_ends_does_not_stop_it(self):
        release, reading = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def blocked(*_args, **_kwargs):
            reading.set()
            release.wait(30)
            return None
        env = self.env()
        with mock.patch.object(env.rec, '_do_reads', blocked):
            with env.rec._drain_lock:
                env.rec._read_tasks.append({'tid': TID})
            env.rec.first_dispatch(TID, 1,
                                   env.obs('META|autonomy|info|auto'))
            self.assertTrue(reading.wait(10))
            env.rec.gate(TID, 'entry-gate', 1, 1, 'STEP_2_5', env.obs())
            self.assertTrue(env.rec.settle(TID))
            self.assertEqual(env.rec.index.tickets[TID].cls, 'simple')
            self.assertEqual(env.rec.record_start(TID, 1, CLICK, 1, 0), '')
            release.set()

    def test_a_held_drain_lock_gives_false_after_the_limit(self):
        env = self.env()
        with env.rec._drain_lock:
            began = time.monotonic()
            self.assertFalse(env.rec.settle(TID, timeout=0.2))
            self.assertEqual(env.rec.record_start(TID, 1, CLICK, 1, 0,
                                                  timeout=0.2),
                             lg.LEDGER_BUSY)
            self.assertLess(time.monotonic() - began, 5)
        self.assertTrue(env.rec.settle(TID))

    def test_an_intent_is_applied_once(self):
        env = self.env(managed=False)
        for generation in range(1, 21):
            env.rec.spawned(TID, 'STEP_4', generation)
            self.assertTrue(env.rec.settle(TID))
        env.rec.drain_once()
        spawns = [r['generation'] for r in env.records()
                  if r.get('type') == 'phase-spawn']
        self.assertEqual(spawns, list(range(1, 21)))

    def test_false_while_something_of_the_ticket_waits(self):
        env = _Env(self)
        env.rec.spawned(TID, 'STEP_4', 1)
        with mock.patch.object(env.rec, '_apply_all', lambda deadline=None: None):
            self.assertFalse(env.rec.settle(TID))
            self.assertTrue(env.rec.settle('TST-8'))
        self.assertTrue(env.rec.settle(TID))

    def test_it_keeps_its_limit_and_the_order(self):
        env = _Env(self)
        done = []

        def slow(job):
            time.sleep(0.02)
            done.append(job)
            return 'skip'
        jobs = [f.Job('note', TID, {'topic': f.TOPIC_GAP, 'ext': {}})
                for _ in range(200)]
        for job in jobs:
            env.rec._queue_job(job)
        with mock.patch.object(env.rec, '_append', slow):
            for call in (lambda: env.rec.settle(TID, timeout=0.2),
                         lambda: not env.rec.record_start(
                             TID, 1, CLICK, 1, 0, timeout=0.2)):
                began = time.monotonic()
                self.assertFalse(call())
                self.assertLess(time.monotonic() - began, 1.5)
        self.assertTrue(0 < len(done) < 200)
        self.assertEqual(done + list(env.rec._jobs), jobs)

    def test_the_intents_keep_the_limit_too(self):
        env = _Env(self)
        for generation in range(1, 101):
            env.rec.spawned(TID, 'STEP_4', generation)
        real = env.rec._apply

        def slow(intent):
            time.sleep(0.02)
            return real(intent)
        with mock.patch.object(env.rec, '_apply', slow):
            self.assertFalse(env.rec.settle(TID, timeout=0.2))
        self.assertTrue(0 < len(env.rec._intents) < 100)
        self.assertTrue(env.rec.settle(TID, timeout=30))

    def test_an_intent_or_record_lost_by_an_error_gives_false_once(self):
        for name in ('_apply', '_append_spawn'):
            env = _Env(self, managed=False)
            env.rec.spawned(TID, 'STEP_4', 1)
            with mock.patch.object(env.rec, name,
                                   side_effect=RuntimeError('x')):
                self.assertFalse(env.rec.settle(TID), name)
            self.assertTrue(env.rec.settle(TID))

    def test_it_leaves_the_planned_reads_alone(self):
        """The drain runs them outside its lock: a pair that is being read
        must not be planned again, nor the count of the pass begin anew."""
        env = _Env(self)
        env.rec._planned.add('pair')
        env.rec._reads[TID] = 3
        env.rec.settle(TID)
        env.rec.record_start(TID, 1, CLICK, 1, 0)
        self.assertEqual(env.rec._planned, {'pair'})
        self.assertEqual(env.rec._reads[TID], 3)

    def test_it_never_raises(self):
        env = _Env(self)
        with mock.patch.object(env.rec, '_apply_all',
                               side_effect=RuntimeError('x')):
            self.assertFalse(env.rec.settle(TID))
            self.assertNotEqual(env.rec.record_start(TID, 1, CLICK, 1, 0),
                                '')
        self.assertIsNone(env.rec.start_of(TID))


if __name__ == '__main__':
    unittest.main()
