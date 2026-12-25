"""Tests for the release rules of fleetd/facts.py (control-recorded-facts,
slice 4b: tasks 4.3c, 4.3d, 4.4b).

A person's terminal decision releases the question keys it names only when
fleetd first sees it while no worker of the ticket runs and its seq is
above the ticket's last reap (F18, F18b, F18c, F25); an approval made while
a worker ran releases nothing and is told once (F18d); a change of a
person-written manifest field releases only between brackets, with the
worker's process group gone and no person decision of that field's group
since the spawn (F18f, F18g, F18h); a rejection resets the class (F18e,
F21); keys fleetd never recorded release nothing (F11m); a restart rebuilds
releases, resets and the reap mark from the ledger (F25b, F25c); the gate
holds on an unreleased key in every mode (F11*); the facts file names the
open keys (CONTROL_OPEN_KEYS); 4.4b moves a policy approval's content id to
the plan at a spawn past the gate. No network, no model, no host setting.
"""

import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402
from fleetd.tests import test_facts as tf  # noqa: E402
from fleetd.tests.test_terminal_decision import Pty  # noqa: E402

TID = tf.TID
_line = tf._line
Q1 = b'- [needs-human] Which store holds the session tokens?\n'
Q2 = b'- [needs-human] Should the export include archived rows?\n'


def _env(test, questions=(Q1, Q2), complexity='simple'):
    extra = b'\n## Open Questions\n' + b''.join(questions)
    env = tf._Env(test, complexity=complexity, notes_extra=extra)
    env.running = set()
    env.alive = set()
    return env


def _recorder(env):
    return f.Recorder(
        env.ledger_dir, env.pending, env.facts_dir,
        repos_root=lambda tid: str(env.repos),
        manifest=lambda tid: env.manifest,
        worker_seen=lambda tid, gen: env.seen.get((tid, gen), False),
        position_of=lambda tid: env.position.get(tid, ''),
        latest_generation=lambda tid: env.latest.get(tid),
        notify=lambda tid, text: env.notices.append((tid, text)),
        log=env.lines.append, threaded=False,
        worker_running=lambda tid: tid in env.running,
        group_alive=lambda pgid: pgid in env.alive)


def _started(env, mode='auto'):
    """A recorder that has read the ledger, the ticket seen at its first
    entry gate (failing), its questions recorded."""
    rec = _recorder(env)
    rec.first_dispatch(TID, 1, env.obs(
        [_line(f'META|autonomy|info|{mode}')], whole=True))
    env.gated(rec)
    rec.drain_once()
    return rec


def _open_keys(rec):
    return sorted(k for k, e in rec.facts_of(TID)['questions'].items()
                  if e['state'] == f.OPEN)


def _prefixes(keys):
    return [f.key_prefix(k) for k in keys]


def _decide(env, test, answer='approve', questions=None, via=None,
            stage=None):
    """A person's terminal decision, as approve.sh / reject.sh record it
    (`stage`: the stage reject.sh read before the reject, R2-1)."""
    pty = Pty(test)
    sources = f.plan_sources(TID, str(env.repos))
    ext = {}
    if questions is not None:
        ext['questions'] = list(questions)
    if via:
        ext['via'] = via
    if stage is not None:
        ext['stage'] = stage
    made = td.decide(
        lg.Ledger(str(env.ledger_dir), log=lambda line: None), TID,
        'plan-approval',
        lambda: td.cid.compute(TID, 'plan-approval', 'plan-v1', sources),
        td.PLAN_QUESTION, td.PLAN_OPTIONS, answer, environ={},
        opener=pty.opener, ext=ext or None)
    test.assertTrue(made.ok, (made.code, made.detail))
    return made.record['seq']


def _spawn_and_reap(env, rec, gen=2, position='STEP_1', pgid=None):
    env.running.add(TID)
    rec.spawned(TID, position, gen)
    rec.drain_once()
    env.running.discard(TID)
    rec.reaped(TID, position, gen, env.obs(), pgid=pgid)
    rec.drain_once()


class Prefixes(unittest.TestCase):

    def test_parse_prefixes_keeps_whole_hex_items_once(self):
        a, b = 'a' * 12, '0123456789ab'
        self.assertEqual(f.parse_prefixes(f'{a},{b},{a}'), [a, b])
        self.assertEqual(f.parse_prefixes(f' {a} ,zz,{"A" * 12}'), [a])
        self.assertEqual(f.parse_prefixes([a, 3, b]), [a, b])
        self.assertEqual(f.parse_prefixes(None), [])

    def test_shown_text_drops_control_and_format_characters(self):
        self.assertEqual(f.shown_text('a\x1b[31mb‮c\td'), 'a[31mbcd')
        self.assertEqual(len(f.shown_text('x' * 500)), f.SHOWN_LIMIT)

    def test_list_questions_marks(self):
        notes = (b'## Open Questions\n'
                 b'- [needs-human] Which store holds the session tokens?\n'
                 b'- ~~[needs-human] Should the export include rows?~~\n'
                 b'- [needs-human] A brand new question nobody keyed?\n')
        bullets = f.read_questions(notes)
        k_open = f.question_key(f.normalise_question(
            '[needs-human] Which store holds the session tokens?'))
        k_answered = f.question_key(
            'Should the export include rows?')
        k_stored = 'c' * 64
        k_bare = 'd' * 64
        listed = f.list_questions(
            ','.join(_prefixes([k_open, k_answered, k_stored, k_bare])),
            bullets, {k_stored: 'A question since deleted from notes'})
        marks = [(p, m) for p, m, _t in listed]
        self.assertEqual(marks[:4], [
            (f.key_prefix(k_open), f.SHOWN_OPEN),
            (f.key_prefix(k_answered), f.SHOWN_ANSWERED),
            (f.key_prefix(k_stored), f.SHOWN_STORED),
            (f.key_prefix(k_bare), f.SHOWN_PREFIX)])
        self.assertEqual(listed[4][1], f.SHOWN_NEW)
        self.assertEqual(len(listed), 5)


class NoteShapes(unittest.TestCase):
    """The `ext` checks of the two notes a rebuild trusts to release a
    question and to reset a class: exactly their keys, each of its type."""

    RESET = {'ticket': TID, 'epoch': 0, 'generation': 2,
             'via': f.VIA_LEDGER, 'decision_seq': 7}
    RELEASE = dict(RESET, keys=['a' * 64, 'b' * 64])

    def _bad(self, good, check, more=()):
        cases = [
            ('extra key', dict(good, x=1)),
            ('no decision_seq', {k: v for k, v in good.items()
                                 if k != 'decision_seq'}),
            ('no ticket', {k: v for k, v in good.items() if k != 'ticket'}),
            ('no via', {k: v for k, v in good.items() if k != 'via'}),
            ('no epoch', {k: v for k, v in good.items() if k != 'epoch'}),
            ('no generation', {k: v for k, v in good.items()
                               if k != 'generation'}),
            ('ticket shape', dict(good, ticket='bad id')),
            ('ticket type', dict(good, ticket=7)),
            ('epoch bool', dict(good, epoch=True)),
            ('epoch negative', dict(good, epoch=-1)),
            ('epoch text', dict(good, epoch='0')),
            ('epoch none', dict(good, epoch=None)),
            ('generation bool', dict(good, generation=False)),
            ('via', dict(good, via='worker')),
            ('seq bool', dict(good, decision_seq=True)),
            ('seq text', dict(good, decision_seq='7')),
            ('seq negative', dict(good, decision_seq=-1)),
        ] + list(more)
        for name, ext in cases:
            with self.subTest(case=name):
                self.assertFalse(check(ext))
        for name, ext in (('none', None), ('list', [good]), ('text', 'x'),
                          ('empty', {})):
            with self.subTest(case=name):
                self.assertFalse(check(ext))

    def _good(self, good, check):
        self.assertTrue(check(good))
        # The manifest path has no decision; an older run has no generation.
        self.assertTrue(check(dict(good, via=f.VIA_MANIFEST,
                                   decision_seq=None, generation=None)))
        # What the ledger writer and the recorder add is not "extra".
        self.assertTrue(check(dict(good, intent='i', _seq=3)))

    def test_class_reset(self):
        self._good(self.RESET, f.class_reset_ext_ok)
        self._bad(self.RESET, f.class_reset_ext_ok,
                  [('a release is not a reset', self.RELEASE)])

    def test_question_release(self):
        self._good(self.RELEASE, f.question_release_ext_ok)
        self.assertTrue(f.question_release_ext_ok(
            dict(self.RELEASE, keys=[])))
        self.assertTrue(f.question_release_ext_ok(
            dict(self.RELEASE, keys=['c' * 64] * 500)))
        self._bad(self.RELEASE, f.question_release_ext_ok, [
            ('a reset is not a release', self.RESET),
            ('too many keys', dict(self.RELEASE, keys=['c' * 64] * 501)),
            ('a prefix', dict(self.RELEASE, keys=['a' * 12])),
            ('63 hex', dict(self.RELEASE, keys=['a' * 63])),
            ('65 hex', dict(self.RELEASE, keys=['a' * 65])),
            ('upper case', dict(self.RELEASE, keys=['A' * 64])),
            ('not hex', dict(self.RELEASE, keys=['g' * 64])),
            ('key type', dict(self.RELEASE, keys=['a' * 64, 5])),
            ('keys text', dict(self.RELEASE, keys='a' * 64)),
            ('keys none', dict(self.RELEASE, keys=None)),
        ])

    def test_a_rebuild_skips_a_reset_with_a_wrong_shape(self):
        # The reader these checks guard: a `class-reset` note with one key
        # too many resets nothing when the ledger is read back.
        for ext, skipped in ((self.RESET, 0), (dict(self.RESET, x=1), 1)):
            with self.subTest(ext=sorted(ext)):
                index = f.FactsIndex()
                index.add({'kind': 'note', 'seq': 9,
                           'topic': f.TOPIC_CLASS_RESET, 'ext': ext})
                self.assertEqual(index.skipped, skipped)


class FactsFile(unittest.TestCase):

    def test_open_keys_are_named_comma_separated(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        self.assertEqual(len(keys), 2)
        found = env.facts_file()
        self.assertEqual(found['CONTROL_OPEN_UNRELEASED'], '2')
        self.assertEqual(sorted(found['CONTROL_OPEN_KEYS'].split(',')),
                         sorted(_prefixes(keys)))

    def test_no_questions_empty_list(self):
        env = _env(self, questions=())
        _started(env)
        self.assertEqual(env.facts_file()['CONTROL_OPEN_KEYS'], '')


class LedgerRelease(unittest.TestCase):

    def test_f18_a_decision_between_brackets_releases_the_keys_it_names(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        seq = _decide(env, self, questions=_prefixes(keys[:1]))
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(_open_keys(rec), keys[1:])
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '1')
        notes = env.notes_of(f.TOPIC_QUESTION_RELEASE)
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['keys'], keys[:1])
        self.assertEqual((notes[0]['via'], notes[0]['decision_seq']),
                         (f.VIA_LEDGER, seq))
        # Applied once: a second release step changes nothing.
        self.assertEqual(rec.release(TID), set())
        rec.drain_once()
        self.assertEqual(len(env.notes_of(f.TOPIC_QUESTION_RELEASE)), 1)

    def test_f18d_a_decision_while_a_worker_runs_releases_nothing(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        _decide(env, self, questions=_prefixes(keys))
        self.assertEqual(rec.release(TID), set())
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        # Still nothing released after the reap: seen during the run.
        self.assertEqual(rec.release(TID), set())
        rec.drain_once()
        self.assertEqual(_open_keys(rec), keys)
        self.assertEqual(len(env.notes_of(f.TOPIC_APPROVAL_DURING_RUN)), 1)
        self.assertEqual(sum('while a worker' in t for _t, t in
                             rec.take_notices()), 1)

    def test_f18c_a_decision_before_the_last_reap_is_not_counted(self):
        # Appended while the worker ran but first read after its reap:
        # its seq is not above the reap's, so it releases nothing.
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        _decide(env, self, questions=_prefixes(keys))
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        rec.release(TID)
        rec.drain_once()
        self.assertEqual(_open_keys(rec), keys)
        self.assertEqual(len(env.notes_of(f.TOPIC_APPROVAL_DURING_RUN)), 1)
        marks = env.notes_of(f.TOPIC_REAP_MARK)
        self.assertEqual(len(marks), 1)

    def _reap_with_head_reads(self, env, rec, failures):
        """Reap the ticket's worker while the ledger's head cannot be read
        `failures` times; the reads tried."""
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        env.running.discard(TID)
        real, calls = lg.read_head, []

        def read(root):
            calls.append(root)
            if len(calls) <= failures:
                return None, lg.HEAD_INVALID
            return real(root)
        with mock.patch.object(lg, 'read_head', read), \
                mock.patch.object(f.time, 'sleep') as nap:
            rec.reaped(TID, 'STEP_4', 2, env.obs())
        self.assertEqual(nap.call_count, len(calls) - 1)
        rec.drain_once()
        return len(calls)

    def test_a_head_read_that_fails_at_the_reap_is_made_again(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        self.assertEqual(
            self._reap_with_head_reads(env, rec, f.REAP_HEAD_TRIES - 1),
            f.REAP_HEAD_TRIES)
        self.assertEqual(len(env.notes_of(f.TOPIC_REAP_MARK)), 1)
        _decide(env, self, questions=_prefixes(keys))
        self.assertEqual(rec.release(TID), {TID})
        self.assertEqual(_open_keys(rec), [])

    def test_an_absent_head_at_the_reap_is_read_once(self):
        env = _env(self)
        rec = _started(env)
        with mock.patch.object(lg, 'read_head',
                               return_value=(None, None)) as read, \
                mock.patch.object(f.time, 'sleep') as nap:
            self.assertIsNone(rec._head_seq(f.REAP_HEAD_TRIES))
        self.assertEqual((read.call_count, nap.call_count), (1, 0))

    def test_an_approval_after_a_reap_with_no_head_gets_its_own_notice(self):
        # Every read at the reap failed: fleetd cannot tell whether the
        # approval was made while the worker ran. The strict answer
        # stands (nothing released); the notice gives the true reason.
        for answer, word in (('approve', 'approval'),
                             ('reject', 'rejection')):
            with self.subTest(answer=answer):
                env = _env(self)
                rec = _started(env)
                keys = _open_keys(rec)
                self.assertEqual(
                    self._reap_with_head_reads(env, rec, 99),
                    f.REAP_HEAD_TRIES)
                self.assertEqual(env.notes_of(f.TOPIC_REAP_MARK), [])
                rec.take_notices()
                _decide(env, self, answer=answer,
                        questions=_prefixes(keys))
                self.assertEqual(rec.release(TID), set())
                rec.drain_once()
                self.assertEqual(_open_keys(rec), keys)
                told = [t for _t, t in rec.take_notices()]
                self.assertEqual(len(told), 1, told)
                self.assertIn('could not read the ledger', told[0])
                self.assertIn(word, told[0])
                self.assertNotIn('made while a worker', told[0])
                self.assertEqual(
                    len(env.notes_of(f.TOPIC_APPROVAL_DURING_RUN)),
                    1 if answer == 'approve' else 0)
                # The next approval, after a reap whose head was read,
                # counts as before.
                if answer == 'approve':
                    _spawn_and_reap(env, rec, gen=3, position='STEP_4')
                    _decide(env, self, questions=_prefixes(keys))
                    self.assertEqual(rec.release(TID), {TID})
                    self.assertEqual(_open_keys(rec), [])

    def test_f11m_a_prefix_fleetd_never_recorded_releases_nothing(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        _decide(env, self, questions=['e' * 12])
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys)

    def test_a_decision_without_questions_releases_nothing(self):
        # Slice 3's approve.sh wrote no `ext.questions`.
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        _decide(env, self)
        rec.release(TID)
        self.assertEqual(_open_keys(rec), keys)

    def test_f25b_restart_rebuilds_releases_and_does_not_reapply(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        _decide(env, self, questions=_prefixes(keys))
        rec.release(TID)
        rec.drain_once()
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(_open_keys(again), [])
        self.assertEqual(again.release(TID), set())
        again.drain_once()
        self.assertEqual(len(env.notes_of(f.TOPIC_QUESTION_RELEASE)), 1)

    def test_f25c_restart_after_a_reap_counts_a_later_decision(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        # fleetd stops; a person approves; fleetd starts again.
        _decide(env, self, questions=_prefixes(keys))
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(again.release(TID), {TID})
        self.assertEqual(_open_keys(again), [])

    def test_f25d_restart_with_a_decision_after_a_spawn_and_no_mark(self):
        # A spawn record, no reap mark (fleetd died with the worker), then
        # a decision: fleetd cannot tell whether a worker ran. Not counted,
        # one note and one notice.
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        _decide(env, self, questions=_prefixes(keys))
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(again.release(TID), set())
        again.drain_once()
        self.assertEqual(_open_keys(again), keys)
        self.assertEqual(len(env.notes_of(f.TOPIC_APPROVAL_IGNORED)), 1)
        self.assertEqual(sum('could not tell' in t for _t, t in
                             again.take_notices()), 1)


class ReviewFixes(unittest.TestCase):
    """The #1002 review: aux workers bracket like phase workers; a live
    process of the worker's group blocks the ledger path; a decision that
    fails to judge is kept; a release read before its key on rebuild."""

    def test_an_aux_worker_s_decision_does_not_count(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        # An inspector runs; it appends a decision and exits before any
        # release step saw it running.
        env.running.add(TID)
        rec.bracket_open(TID)
        _decide(env, self, questions=_prefixes(keys))
        env.running.discard(TID)
        rec.bracket_closed(TID, 2, pgid=777)
        rec.drain_once()
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys)

    def test_a_live_group_blocks_the_ledger_path(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec, pgid=4242)
        env.alive.add(4242)          # a process the worker left behind
        _decide(env, self, questions=_prefixes(keys))
        self.assertEqual(rec.release(TID), set())
        rec.drain_once()
        self.assertEqual(_open_keys(rec), keys)
        self.assertEqual(len(env.notes_of(f.TOPIC_APPROVAL_DURING_RUN)), 1)

    def test_a_snapshot_taken_while_the_group_lives_is_not_between(self):
        env = _env(self)
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec, pgid=4242)
        env.alive.add(4242)
        rec.release(TID)                 # snapshot while the group lives
        env.manifest = dict(env.manifest, questions_ack={
            'at': '2026-12-12T10:00:00Z', 'keys': _prefixes(keys)})
        env.alive.discard(4242)          # the leftover exits
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys)

    def test_a_decision_that_fails_to_judge_is_kept(self):
        env = _env(self)
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        _decide(env, self, questions=_prefixes(keys))
        real = rec._judge
        rec._judge = lambda *a: (_ for _ in ()).throw(RuntimeError('x'))
        self.assertEqual(rec.release(TID), set())
        rec._judge = real
        self.assertEqual(rec.release(TID), {TID})
        self.assertEqual(_open_keys(rec), [])

    def test_a_release_read_before_its_key_applies_on_rebuild(self):
        index = f.FactsIndex()
        key = 'a' * 64
        index.apply_question_release({
            'ticket': TID, 'epoch': 0, 'generation': None, 'keys': [key],
            'via': f.VIA_LEDGER, 'decision_seq': 5})
        index.apply_fact({
            'ticket': TID, 'epoch': 0, 'fact': f.FACT_QUESTIONS,
            'value': {'key': key, 'text': 'Which store is used?',
                      'state': f.OPEN},
            'from': None, 'source': 'boundary', 'generation': 1})
        self.assertEqual(index.ticket(TID).open_unreleased(), 0)

    def test_reap_mark_lands_after_its_spawn_record(self):
        env = _env(self)
        rec = _started(env)
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)    # not drained yet
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_4', 2, env.obs(), pgid=None)
        rec.drain_once()
        kinds = [(r['kind'], r.get('topic') or r.get('type'))
                 for r in env.records()]
        spawn = kinds.index(('policy', 'phase-spawn'))
        mark = kinds.index(('note', f.TOPIC_REAP_MARK))
        self.assertLess(spawn, mark)


class ManifestRelease(unittest.TestCase):

    def _ack(self, env, keys, at='2026-12-12T10:00:00Z'):
        env.manifest = dict(env.manifest or {})
        env.manifest['questions_ack'] = {'at': at, 'keys': _prefixes(keys)}

    def test_f18f_an_ack_between_brackets_releases(self):
        env = _env(self)
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec, pgid=4242)
        rec.release(TID)                     # snapshot between brackets
        self._ack(env, keys[:1])
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(_open_keys(rec), keys[1:])
        note = env.notes_of(f.TOPIC_QUESTION_RELEASE)[-1]
        self.assertEqual((note['via'], note['decision_seq']),
                         (f.VIA_MANIFEST, None))

    def test_f18g_a_live_process_group_blocks_the_manifest_path(self):
        env = _env(self)
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec, pgid=4242)
        rec.release(TID)
        env.alive.add(4242)                  # a grandchild still lives
        self._ack(env, keys)
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys)

    def test_a_change_first_seen_at_a_reap_never_counts(self):
        env = _env(self)
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        keys = _open_keys(rec)
        rec.release(TID)
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        self._ack(env, keys)                 # written during the run
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys)

    def test_f18h_a_ledger_decision_disables_the_field_until_the_spawn(self):
        # A decision during the run (not counted) plus the ack it wrote:
        # the ack must not release by the manifest path either.
        env = _env(self)
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        rec.release(TID)
        env.running.add(TID)
        _decide(env, self, questions=_prefixes(keys))
        rec.release(TID)                     # judged now: during a run
        env.running.discard(TID)
        self._ack(env, keys)
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys)

    def test_rev_and_policy_fields_are_never_compared(self):
        env = _env(self)
        env.manifest = {'stage': 'Approve', 'rev': 1}
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        rec.release(TID)
        env.manifest = {'stage': 'Approve', 'rev': 7,
                        'questions_unreleased': 2,
                        'last_approval': {'provenance': 'policy',
                                          'at': 'x'}}
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys)


class ClassReset(unittest.TestCase):

    def test_f18e_a_rejection_resets_the_class_and_the_next_is_taken(self):
        env = _env(self, questions=(), complexity='complex')
        rec = _started(env)
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        _spawn_and_reap(env, rec)
        _decide(env, self, answer='reject')
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], '')
        self.assertEqual(len(env.notes_of(f.TOPIC_CLASS_RESET)), 1)
        # Re-appraised as simple: before the entry gate, no class yet.
        env.write_notes('simple')
        rec.reaped(TID, 'STEP_2', 3, env.obs())
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], '')
        env.gated(rec, generation=3)
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'simple')
        # And a restart replays it the same way.
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['class'], 'simple')

    def test_a_rejection_during_a_run_resets_nothing(self):
        env = _env(self, questions=(), complexity='complex')
        rec = _started(env)
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 2)
        _decide(env, self, answer='reject')
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        # S4: the person hears about it once, when the worker is reaped.
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        rec.release(TID)
        told = [m for _, m in rec.take_notices() if 'rejection' in m]
        self.assertEqual(len(told), 1, told)
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')

    def test_manifest_last_reject_resets_between_brackets(self):
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        _spawn_and_reap(env, rec)
        rec.release(TID)
        env.manifest = {'stage': 'Todo',
                        'last_reject': {'at': '2026-12-12T11:00:00Z'}}
        self.assertEqual(rec.release(TID), {TID})
        self.assertEqual(rec.facts_of(TID)['class'], '')

    def test_r2_1_a_rejection_read_past_the_gate_resets_nothing(self):
        # Round 2 of the slice 4b review, R2-1: reject.sh runs `flow.sh
        # human-reject` first, so the manifest is Todo when fleetd judges.
        # The decision carries the stage reject.sh read before it.
        for stage in ('Review', 'UAT', 'Ready'):
            with self.subTest(stage=stage):
                env = _env(self, questions=(), complexity='complex')
                env.manifest = {'stage': 'Todo'}
                rec = _started(env, 'semi-auto')
                _spawn_and_reap(env, rec, position='STEP_4')
                _decide(env, self, answer='reject', stage=stage)
                self.assertEqual(rec.release(TID), set())
                rec.drain_once()
                self.assertEqual(rec.facts_of(TID)['class'], 'complex')
                self.assertEqual(
                    len(env.notes_of(f.TOPIC_REJECT_IGNORED)), 1)
                self.assertEqual(len(rec.take_notices()), 1)
                self.assertEqual(rec.health()['reject_not_counted'], 1)
                # A restart keeps it not counted.
                again = _recorder(env)
                again.drain_once()
                self.assertEqual(again.release(TID), set())
                self.assertEqual(again.facts_of(TID)['class'], 'complex')

    def test_r2_1_a_rejection_read_before_the_gate_resets(self):
        for stage in ('Approve', 'Todo'):
            with self.subTest(stage=stage):
                env = _env(self, questions=(), complexity='complex')
                env.manifest = {'stage': 'Todo'}
                rec = _started(env, 'semi-auto')
                _spawn_and_reap(env, rec, position='STEP_4')
                _decide(env, self, answer='reject', stage=stage)
                self.assertEqual(rec.release(TID), {TID})
                self.assertEqual(rec.facts_of(TID)['class'], '')
                self.assertEqual(rec.health()['reject_not_counted'], 0)

    def test_r2_1_a_decision_without_a_stage_is_judged_as_before(self):
        # An older pipeline's reject.sh: no `ext.stage`; the manifest at
        # Todo is the test, so the class resets past the gate.
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env, 'semi-auto')
        _spawn_and_reap(env, rec, position='STEP_4')
        _decide(env, self, answer='reject')
        self.assertEqual(rec.release(TID), {TID})
        self.assertEqual(rec.facts_of(TID)['class'], '')

    def test_s1_the_manifest_path_past_the_gate_not_at_todo_resets_nothing(
            self):
        # The manifest path (`last_reject`) keeps the Todo test.
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Ready'}
        rec = _started(env, 'semi-auto')
        _spawn_and_reap(env, rec, position='STEP_4')
        rec.release(TID)
        env.manifest = {'stage': 'Ready',
                        'last_reject': {'at': '2026-12-12T11:00:00Z'}}
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        self.assertEqual(rec.health()['reject_not_counted'], 1)

    def test_a_failed_fork_closes_the_bracket_again(self):
        # Round 2 of the slice 4b review, nit: `prepare_spawn` opens the
        # bracket before the fork; when the fork raises, `spawn_failed`
        # puts the state back, so a person's change after it still counts.
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        _spawn_and_reap(env, rec)
        rec.release(TID)
        rec.prepare_spawn(TID, 'STEP_2', 3)
        rec.spawn_failed(TID)
        env.manifest = {'stage': 'Todo',
                        'last_reject': {'at': '2026-12-12T11:00:00Z'}}
        self.assertEqual(rec.release(TID), {TID})
        self.assertEqual(rec.facts_of(TID)['class'], '')

    def test_a_spawn_failure_with_no_preparation_changes_nothing(self):
        env = _env(self, questions=(), complexity='complex')
        rec = _started(env)
        rec.spawn_failed(TID)
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')

    def test_s1_after_a_reset_the_class_waits_for_the_gate(self):
        # A reset, then a boundary past the gate that is not a gate: the
        # class stays unset (a missing fact never loosens) until the gate.
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env, 'semi-auto')
        _spawn_and_reap(env, rec)
        _decide(env, self, answer='reject')
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        env.write_notes('simple')
        env.running.add(TID)
        rec.spawned(TID, 'STEP_4', 3)
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_4_5', 3, env.obs())
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], '')
        env.gated(rec, generation=4)
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'simple')


class FaultReplay(unittest.TestCase):
    """Round 2 of the slice 4b review, nit: notes queued before the first
    read (a fault) are laid over the ledger as a rebuild would read them."""

    def test_queued_release_notes_are_replayed_at_the_first_read(self):
        env = _env(self, questions=())
        rec = _recorder(env)
        ext = {'ticket': TID, 'epoch': 0, 'generation': None}
        rec._jobs.append(f.Job('spawn', TID, {'late': False},
                               spawn=('STEP_4', 2)))
        rec._jobs.append(f.Job('note', TID, {
            'topic': f.TOPIC_REAP_MARK, 'ext': dict(ext, reap_seq=7)}))
        for topic, seq in ((f.TOPIC_REJECT_IGNORED, 11),
                           (f.TOPIC_APPROVAL_DURING_RUN, 12),
                           (f.TOPIC_APPROVAL_IGNORED, 13)):
            rec._jobs.append(f.Job('note', TID, {
                'topic': topic, 'ext': dict(ext, decision_seq=seq)}))
        rec._open()
        self.assertEqual(rec.state, 'ok')
        self.assertTrue({11, 12, 13} <= rec.index.applied.get(TID, set()))
        mark_seq, reap_seq = rec.index.reap_marks[TID]
        self.assertEqual(reap_seq, 7)
        self.assertGreater(mark_seq, rec.index.spawn_seq[TID])
        self.assertEqual(rec.index.reap_seq_of(TID, 99), (7, True))


class JudgeCap(unittest.TestCase):

    def test_a_decision_whose_judging_always_raises_is_given_up(self):
        # Round 2 of the slice 4b review, nit: no judging without end.
        env = _env(self)
        rec = _started(env)
        _spawn_and_reap(env, rec)
        rec.release(TID)

        def boom(*_a, **_kw):
            raise RuntimeError('cannot judge')
        rec._judge = boom
        _decide(env, self, questions=_prefixes(_open_keys(rec)))
        for _ in range(f.JUDGE_TRIES + 3):
            self.assertEqual(rec.release(TID), set())
        health = rec.health()
        self.assertEqual(health['release_errors'], f.JUDGE_TRIES)
        self.assertEqual(health['release_given_up'], 1)
        told = [m for _t, m in rec.take_notices() if 'could not be' in m]
        self.assertEqual(len(told), 1)
        self.assertEqual(rec._unclassified, [])
        self.assertEqual(len(_open_keys(rec)), 2)


class PrefixCollision(unittest.TestCase):

    def test_a_shared_prefix_releases_neither_key(self):
        env = _env(self)
        rec = _started(env)
        facts = rec.index.tickets[TID]
        one = 'ab' * 6 + '0' * 52
        two = 'ab' * 6 + '1' * 52
        for key in (one, two):
            facts.questions[key] = {'state': f.OPEN}
        epoch = facts.epoch
        rec._release_keys(TID, [f.key_prefix(one)], f.VIA_LEDGER, None,
                          epoch, None)
        self.assertEqual(facts.questions[one]['state'], f.OPEN)
        self.assertEqual(facts.questions[two]['state'], f.OPEN)
        self.assertEqual(rec.health()['release_prefix_shared'], 1)


class Gate(unittest.TestCase):

    def test_an_unreleased_key_holds_in_auto_even_with_a_human_approval(self):
        env = _env(self)
        rec = _started(env, 'auto')
        env.manifest = {'stage': 'Approve', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'mismatch')
        self.assertEqual(rec.health()['gate_unreleased_hold'], 1)

    def test_a_gate_held_for_an_unreleased_key_approves_nothing(self):
        # The worker took the bullets out, so today's count is 0 and the
        # bash gate passes; the keys fleetd recorded stay open. The answer
        # is `mismatch`, and what the drain writes agrees with it: no
        # policy approval of the plan, in memory, in the file, in the
        # ledger or after a restart. Twice: the second gate finds the
        # approval already `none`, so no clear note follows it.
        for gates in ((2,), (2, 3)):
            with self.subTest(gates=gates):
                env = _env(self)
                rec = _started(env, 'auto')
                self.assertEqual(len(_open_keys(rec)), 2)
                env.write_notes('simple', b'\n## Open Questions\n')
                for gen in gates:
                    obs = env.obs()
                    self.assertEqual(obs.get('open_count'), 0)
                    self.assertEqual(
                        rec.gate(TID, 'entry-gate', 0, gen, 'STEP_2_5', obs),
                        'mismatch')
                    rec.drain_once()
                self.assertEqual(len(_open_keys(rec)), 2)
                self.assertEqual(env.policies('plan-approval'), [])
                self.assertEqual(rec.facts_of(TID)['approval'],
                                 (f.NONE, None))
                self.assertIsNone(rec.facts_of(TID)['policy_plan'])
                self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                                 'none')
                again = _recorder(env)
                again.drain_once()
                self.assertNotEqual(
                    (again.facts_of(TID)['approval'] or (f.NONE,))[0],
                    f.POLICY)

    def test_a_gate_held_for_an_unreleased_key_observes_no_approval(self):
        # The same gate with a person's approval in the manifest: the
        # answer is `mismatch`, so the drain records no `human-observed`
        # approval and no `approval-observed` note, now or after a restart.
        for gates in ((2,), (2, 3)):
            with self.subTest(gates=gates):
                env = _env(self)
                rec = _started(env, 'auto')
                env.manifest = {'stage': 'Approve', 'approved': True,
                                'approval_provenance': 'human'}
                for gen in gates:
                    self.assertEqual(
                        rec.gate(TID, 'entry-gate', 0, gen, 'STEP_2_5',
                                 env.obs()),
                        'mismatch')
                    rec.drain_once()
                self.assertEqual(len(_open_keys(rec)), 2)
                self.assertEqual(rec.facts_of(TID)['approval'],
                                 (f.NONE, None))
                self.assertEqual(
                    env.notes_of(f.TOPIC_APPROVAL_OBSERVED), [])
                self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                                 'none')
                again = _recorder(env)
                again.drain_once()
                self.assertEqual(
                    (again.facts_of(TID)['approval'] or (f.NONE,))[0],
                    f.NONE)

    def test_released_keys_leave_today_s_rule(self):
        # Released: today's rule over the open bullets applies again (a
        # person's approval in the manifest passes it).
        env = _env(self)
        rec = _started(env, 'auto')
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        _decide(env, self, questions=_prefixes(keys))
        rec.release(TID)
        env.manifest = {'stage': 'Approve', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 3, 'STEP_2_5', env.obs()),
            'human')

    def test_question_unmatched_is_counted_on_health(self):
        env = _env(self)
        rec = _started(env)
        env.write_notes('simple', b'\n## Open Questions\n')
        rec.reaped(TID, 'STEP_4', 2, env.obs())
        rec.drain_once()
        health = rec.health()
        self.assertEqual(health['question_unmatched'], 2)
        self.assertEqual(health['questions_open'], 2)


class PolicyFollowsThePlan(unittest.TestCase):
    """4.4b: a policy approval's content id moves to the plan at a spawn
    past the gate while fleetd's rule still gives policy."""

    def test_spawn_past_the_gate_moves_the_policy_content_id(self):
        env = _env(self, questions=())
        rec = _started(env, 'auto')
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')
        first = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        (env.tdir / 'simple-fix.md').write_bytes(b'# Simple fix\nmore\n')
        rec.spawned(TID, 'STEP_4', 3)
        moved = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        self.assertNotEqual(moved, first)
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')

    def test_complex_auto_with_an_answered_question_follows_the_plan(self):
        # The rule at the spawn reads notes.md's open count, as the drain's
        # `plan-changed` check does (review of #1002).
        env = _env(self, questions=(), complexity='complex')
        rec = _started(env, 'auto')
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')
        first = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        (env.tdir / 'simple-fix.md').write_bytes(b'# Simple fix\nmore\n')
        rec.spawned(TID, 'STEP_4', 3)
        self.assertNotEqual(env.facts_file()['CONTROL_APPROVAL_CONTENT_ID'],
                            first)

    def test_the_id_is_written_before_the_fork(self):
        # S3 of the review of #1002: `prepare_spawn` (before the fork)
        # writes the moved id; `spawned` (after the fork) keeps it.
        env = _env(self, questions=())
        rec = _started(env, 'auto')
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        first = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        (env.tdir / 'simple-fix.md').write_bytes(b'# Simple fix\nmore\n')
        snap = rec.prepare_spawn(TID, 'STEP_4', 3)
        moved = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        self.assertNotEqual(moved, first)
        self.assertEqual(moved, snap.content_id)
        rec.spawned(TID, 'STEP_4', 3, snap=snap)
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL_CONTENT_ID'],
                         moved)
        self.assertEqual(env.facts_file()['CONTROL_WORKER_RUNNING'], '1')

    def test_an_unreleased_key_keeps_the_record_from_moving_too(self):
        # Round 2 of the slice 4b review, nit: the drain's `plan-changed`
        # record has the `open_unreleased() == 0` condition `prepare_spawn`
        # has, so a rebuild cannot adopt a plan the file did not move to.
        env = _env(self, questions=())
        rec = _started(env, 'auto')
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        first = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        before = len(env.policies('plan-approval'))
        rec.index.tickets[TID].questions['ab' * 32] = {'state': f.OPEN}
        (env.tdir / 'simple-fix.md').write_bytes(b'# Simple fix\nmore\n')
        rec.spawned(TID, 'STEP_4', 3)
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL_CONTENT_ID'],
                         first)
        self.assertEqual(len(env.policies('plan-approval')), before)
        # A restart rebuilds the same approval from the records.
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(again.index.tickets[TID].policy_plan, first)

    def test_r2_2_a_folder_deeper_than_two_levels_records_no_plan_id(self):
        # Round 2 of the slice 4b review, R2-2, a known limit: fleetd's
        # lookup (depth 2 under REPOS_ROOT) finds no plan in a deeper
        # ticket folder, so the policy approval carries no id, and the
        # implement gate refuses it (CONTROL_APPROVAL_STALE).
        env = _env(self, questions=())
        rec = _started(env, 'auto')
        deep = env.repos / 'a' / 'b'
        deep.mkdir(parents=True)
        env.tdir.rename(deep / env.tdir.name)
        self.assertIsNone(f.plan_sources(TID, str(env.repos)))
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')
        self.assertEqual(
            env.facts_file().get('CONTROL_APPROVAL_CONTENT_ID', ''), '')

    def test_a_spawn_before_the_gate_moves_nothing(self):
        env = _env(self, questions=())
        rec = _started(env, 'auto')
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        first = env.facts_file()['CONTROL_APPROVAL_CONTENT_ID']
        (env.tdir / 'simple-fix.md').write_bytes(b'# Simple fix\nmore\n')
        rec.spawned(TID, 'STEP_2', 3)
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL_CONTENT_ID'],
                         first)


class GapsA(unittest.TestCase):
    """Design rows the 8.4 coverage audit found missing or partial (Table
    C, "Gaps"): F18h, F18g (`last_reject`), F25c, F25d, F18e (first-gate
    mark after a rebuild)."""

    def _ack(self, env, keys, at='2026-12-12T10:00:00Z'):
        env.manifest = dict(env.manifest or {})
        env.manifest['questions_ack'] = {'at': at, 'keys': _prefixes(keys)}

    def test_f18h_a_reject_appended_after_the_next_spawn_resets_nothing(self):
        """F18h: a reject decision whose ledger append was delayed by a
        held lock until after the next spawn -> no reset (first seen while
        a worker runs)."""
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env, 'semi-auto')
        _spawn_and_reap(env, rec, gen=2, position='STEP_1')
        rec.release(TID)
        # The person ran reject.sh between brackets, but its append waited
        # on the ledger lock; the next worker started before it landed.
        env.running.add(TID)
        rec.spawned(TID, 'STEP_2', 3)
        rec.drain_once()
        _decide(env, self, answer='reject', stage='Todo')
        self.assertEqual(rec.release(TID), set())   # first seen: running
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_2', 3, env.obs())
        rec.drain_once()
        self.assertEqual(rec.release(TID), set())
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        self.assertEqual(env.notes_of(f.TOPIC_CLASS_RESET), [])
        self.assertEqual(rec.health()['reject_not_counted'], 1)
        # A restart does not count it either.
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(again.release(TID), set())
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['class'], 'complex')
        self.assertEqual(env.notes_of(f.TOPIC_CLASS_RESET), [])

    def test_f18h_control_the_same_reject_between_brackets_resets(self):
        """F18h control: the same decision first seen between brackets
        resets (so the test above fails if the running check is lost)."""
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env, 'semi-auto')
        _spawn_and_reap(env, rec, gen=2, position='STEP_1')
        rec.release(TID)
        _decide(env, self, answer='reject', stage='Todo')
        self.assertEqual(rec.release(TID), {TID})
        self.assertEqual(rec.facts_of(TID)['class'], '')

    def test_f18g_last_reject_written_inside_a_bracket_resets_nothing(self):
        """F18g: `last_reject` written inside a worker's bracket -> no
        reset."""
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env)
        rec.release(TID)                     # snapshot between brackets
        env.running.add(TID)
        rec.spawned(TID, 'STEP_1', 2)
        rec.drain_once()
        env.manifest = {'stage': 'Todo',
                        'last_reject': {'at': '2026-12-12T11:00:00Z'}}
        self.assertEqual(rec.release(TID), set())   # during the run
        env.running.discard(TID)
        rec.reaped(TID, 'STEP_1', 2, env.obs())
        rec.drain_once()
        self.assertEqual(rec.release(TID), set())   # first seen at the reap
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        self.assertEqual(env.notes_of(f.TOPIC_CLASS_RESET), [])

    def test_f18g_a_live_worker_group_blocks_last_reject(self):
        """F18g: `last_reject` written by a surviving worker-group process
        -> no reset; once the group is gone a later change counts."""
        env = _env(self, questions=(), complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env)
        _spawn_and_reap(env, rec, position='STEP_1', pgid=4242)
        rec.release(TID)                     # snapshot between brackets
        env.alive.add(4242)                  # a grandchild still lives
        env.manifest = {'stage': 'Todo',
                        'last_reject': {'at': '2026-12-12T11:00:00Z'}}
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        # The group exits: the change it was seen with is not counted later.
        env.alive.discard(4242)
        self.assertEqual(rec.release(TID), set())
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        self.assertEqual(env.notes_of(f.TOPIC_CLASS_RESET), [])

    def test_f25c_a_counted_decision_releases_and_the_manifest_does_not(
            self):
        """F25c: a person-side decision since the latest spawn and a
        manifest change -> only the decision releases."""
        env = _env(self)
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        rec.release(TID)                     # snapshot between brackets
        seq = _decide(env, self, questions=_prefixes(keys[:1]))
        self._ack(env, keys[1:])
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(_open_keys(rec), keys[1:])
        notes = env.notes_of(f.TOPIC_QUESTION_RELEASE)
        self.assertEqual([(n['via'], n['decision_seq'], n['keys'])
                          for n in notes],
                         [(f.VIA_LEDGER, seq, keys[:1])])
        # Later passes do not let the manifest change in either.
        self.assertEqual(rec.release(TID), set())
        self.assertEqual(_open_keys(rec), keys[1:])

    def test_f25c_after_a_restart_the_rebuilt_decision_still_disables(self):
        """F25c (restart): the rebuild marks the approve field decided
        since the spawn; the decision releases, the manifest does not."""
        env = _env(self)
        env.manifest = {'stage': 'Approve'}
        rec = _started(env)
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec)
        _decide(env, self, questions=_prefixes(keys[:1]))
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(again.release(TID), {TID})  # snapshot taken too
        again.drain_once()
        self.assertEqual(_open_keys(again), keys[1:])
        self._ack(env, keys[1:])
        self.assertEqual(again.release(TID), set())
        self.assertEqual(_open_keys(again), keys[1:])

    def test_f25d_a_reject_does_not_disable_questions_ack(self):
        """F25d: a reject decision since the latest spawn; `questions_ack`
        changed between brackets -> the ack still releases."""
        env = _env(self, complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env, 'semi-auto')
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec, position='STEP_1')
        rec.release(TID)                     # snapshot between brackets
        _decide(env, self, answer='reject', stage='Todo')
        self._ack(env, keys[:1])
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], '')
        self.assertEqual(_open_keys(rec), keys[1:])
        note = env.notes_of(f.TOPIC_QUESTION_RELEASE)[-1]
        self.assertEqual((note['via'], note['keys']),
                         (f.VIA_MANIFEST, keys[:1]))

    def test_f25d_after_a_restart_a_reject_does_not_disable_the_ack(self):
        """F25d (restart): a rebuilt reject decision disables only
        `last_reject`; a later `questions_ack` change releases."""
        env = _env(self, complexity='complex')
        env.manifest = {'stage': 'Todo'}
        rec = _started(env, 'semi-auto')
        keys = _open_keys(rec)
        _spawn_and_reap(env, rec, position='STEP_1')
        _decide(env, self, answer='reject', stage='Todo')
        again = _recorder(env)
        again.drain_once()
        again.release(TID)                   # judged; snapshot between
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['class'], '')
        self._ack(env, keys[:1])
        self.assertEqual(again.release(TID), {TID})
        self.assertEqual(_open_keys(again), keys[1:])

    def test_f18e_a_rebuild_keeps_the_class_and_the_questions_gate_mark(
            self):
        """F18e: F18, then a restart rebuilds the index -> the class is
        still `simple`; the questions' first-gate mark is unchanged."""
        env = _env(self, complexity='complex')
        rec = _started(env)
        keys = _open_keys(rec)
        live = rec.index.tickets[TID]
        self.assertTrue(live.questions_gate_seen)
        _spawn_and_reap(env, rec)
        _decide(env, self, answer='reject')
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        # The reset clears the class's mark only.
        self.assertFalse(live.class_gate_seen)
        self.assertTrue(live.questions_gate_seen)
        env.write_notes('simple', b'\n## Open Questions\n' + Q1 + Q2)
        rec.reaped(TID, 'STEP_2', 3, env.obs())
        rec.drain_once()
        env.gated(rec, generation=3)
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'simple')
        again = _recorder(env)
        again.drain_once()
        rebuilt = again.index.tickets[TID]
        self.assertEqual(again.facts_of(TID)['class'], 'simple')
        self.assertEqual(rebuilt.questions_gate_seen,
                         live.questions_gate_seen)
        self.assertEqual(rebuilt.class_gate_seen, live.class_gate_seen)
        self.assertEqual(_open_keys(again), keys)

    def test_f18e_a_rebuild_keeps_the_gate_mark_with_no_questions(self):
        """F18e, no open questions: the questions' first-gate mark after
        the rebuild equals the live one."""
        env = _env(self, questions=(), complexity='complex')
        rec = _started(env)
        _spawn_and_reap(env, rec)
        _decide(env, self, answer='reject')
        rec.release(TID)
        rec.drain_once()
        env.write_notes('simple')
        rec.reaped(TID, 'STEP_2', 3, env.obs())
        rec.drain_once()
        env.gated(rec, generation=3)
        rec.drain_once()
        live = rec.index.tickets[TID]
        again = _recorder(env)
        again.drain_once()
        rebuilt = again.index.tickets[TID]
        self.assertEqual(again.facts_of(TID)['class'], 'simple')
        self.assertEqual(rebuilt.questions_gate_seen,
                         live.questions_gate_seen)



Q3 = b'- [needs-human] May the report run on weekends?\n'


class GateMarkParity(unittest.TestCase):
    """F18e (0.115.5): the first-gate marks a rebuild gives equal the live
    ones, through a gate with no open question (with and without a class
    that reads), a class reset and a new epoch; a question seen at a
    pre-gate boundary after the restart is recorded as it is live."""

    def _no_class(self, env, questions=b''):
        # notes.md with no `## Complexity` section: no class reads.
        extra = b'\n## Open Questions\n' + questions if questions else b''
        (env.tdir / 'notes.md').write_bytes(b'# Notes\n' + extra)

    def _marks(self, rec):
        facts = rec.index.tickets[TID]
        return (facts.class_gate_seen, facts.questions_gate_seen)

    def _same(self, rec, env):
        again = _recorder(env)
        again.drain_once()
        self.assertEqual(self._marks(again), self._marks(rec))
        return again

    def _reappraise_with_q3(self, env, rec, gen=2):
        """A pre-gate boundary (the reap of a STEP_1 re-appraisal) that
        sees a new open question."""
        env.write_notes('simple', b'\n## Open Questions\n' + Q3)
        _spawn_and_reap(env, rec, gen=gen, position='STEP_1')
        return [e['text'] for e in rec.facts_of(TID)['questions'].values()]

    def test_a_gate_with_a_class_and_no_question_then_a_restart(self):
        env = _env(self, questions=(), complexity='complex')
        rec = _started(env)
        self.assertEqual(self._marks(rec), (True, True))
        self.assertEqual(env.notes_of(f.TOPIC_GATE_SEEN), [])  # class note
        again = self._same(rec, env)
        live = self._reappraise_with_q3(env, rec)
        rebuilt = self._reappraise_with_q3(env, again, gen=3)
        self.assertEqual(len(live), 1)
        self.assertEqual(rebuilt, live)

    def test_a_gate_with_no_class_and_no_question_then_a_restart(self):
        env = _env(self, questions=())
        self._no_class(env)
        rec = _started(env)
        self.assertEqual(self._marks(rec), (True, True))
        (note,) = env.notes_of(f.TOPIC_GATE_SEEN)
        self.assertEqual((note['epoch'], note['position']), (0, 'STEP_2_5'))
        self.assertTrue(f.gate_seen_ext_ok(note))
        self.assertFalse(f.gate_seen_ext_ok(dict(note, x=1)))
        self.assertIn(f.TOPIC_GATE_SEEN, f.NOTE_TOPICS)
        again = self._same(rec, env)
        live = self._reappraise_with_q3(env, rec)
        rebuilt = self._reappraise_with_q3(env, again, gen=3)
        self.assertEqual(len(live), 1)
        self.assertEqual(rebuilt, live)
        # A second gate sets no mark: no second note.
        env.gated(rec, generation=4)
        rec.drain_once()
        self.assertEqual(len(env.notes_of(f.TOPIC_GATE_SEEN)), 1)

    def test_a_class_reset_clears_the_class_mark_in_both(self):
        env = _env(self, questions=(), complexity='complex')
        rec = _started(env)
        _spawn_and_reap(env, rec)
        _decide(env, self, answer='reject')
        self.assertEqual(rec.release(TID), {TID})
        rec.drain_once()
        self.assertEqual(self._marks(rec), (False, True))
        self._same(rec, env)
        # The next gate, its class not read: the class mark is back, from
        # the `gate-seen` note after a restart.
        self._no_class(env)
        rec.reaped(TID, 'STEP_2', 3, env.obs())
        rec.drain_once()
        env.gated(rec, generation=3)
        rec.drain_once()
        self.assertEqual(self._marks(rec), (True, True))
        self.assertEqual(len(env.notes_of(f.TOPIC_GATE_SEEN)), 1)
        self._same(rec, env)

    def test_a_new_epoch_starts_with_no_mark_in_both(self):
        env = _env(self, questions=(), complexity='complex')
        self._no_class(env)
        rec = _started(env)
        self.assertEqual(self._marks(rec), (True, True))
        rec.terminal(TID, 1, 'done')
        rec.drain_once()
        rec.first_dispatch(TID, 2, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['epoch'], 1)
        self.assertEqual(self._marks(rec), (False, False))
        again = self._same(rec, env)
        self.assertEqual(again.facts_of(TID)['epoch'], 1)
        # Before the new epoch's gate a pre-gate question is not recorded,
        # live or rebuilt.
        self.assertEqual(self._reappraise_with_q3(env, rec, gen=3), [])
        self.assertEqual(self._reappraise_with_q3(env, again, gen=4), [])

if __name__ == '__main__':
    unittest.main()
