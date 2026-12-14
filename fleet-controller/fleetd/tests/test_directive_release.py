"""A person's confirm or reject of a Branch Directive change, and the
release that follows (control-recorded-facts slice 6b-C; plan-6b 3.5 to
3.8, section 7).

fleetd's side: `Recorder.directive_decisions`, called by the supervisor's
control-hold pass before the level-triggered step, finds the person's
`directive-change` decision for the epic's pending record with
`find_decision` and counts it only for its own episode (P18). A confirm is
one `directive-effective` note (`how: confirmed`): the episode ends and the
level step releases the children. A reject is told once; the hold stays.
A confirmed change of Branch replaces the active children's `branch`
record (3.8, F24, F24b, F24c, F24e).

The decisions are made by the real command (`terminal_decision.py
directive-change`) on a pseudo-terminal, as a person would.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_directive_release.py -v
"""
import io
import os
import subprocess
import sys
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_hold as hm  # noqa: E402
from fleetd import control_lines as cl  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402
from fleetd.tests.test_facts import TID as RTID  # noqa: E402
from fleetd.tests.test_facts_directive import OTHER  # noqa: E402
from fleetd.tests.test_facts_directive_hold import (  # noqa: E402
    EPIC, _B1, _got, _malformed, _manifest)
from fleetd.tests.test_terminal_decision import Pty  # noqa: E402


def person(test, ledger_dir, epic=EPIC, reject=False, token=None,
           environ=None, state_dir=None):
    """Run the confirm command as a person at a terminal: the token typed
    is the pending record's first 12 characters unless `token` is given.
    Returns (exit code, stdout, stderr)."""
    if token is None:
        reader = lg.open_reader(str(ledger_dir))
        entry = f.directive_entry_from_records(reader.records, epic)
        pending = entry['pending'] if entry else None
        token = pending['record']['sha256'][:12] if pending else 'x'
    pty = Pty(test)
    pty.type(token + '\n')
    env = {k: v for k, v in os.environ.items() if k not in td.AGENT_NAMES}
    for name in ('FLEET_CONTROL_STATE_DIR', 'FLEET_STATE_DIR',
                 'FLEETD_WORKSPACE', 'REPOS_ROOT'):
        env.pop(name, None)
    if state_dir is not None:
        env['FLEET_STATE_DIR'] = str(state_dir)
    env.update(environ or {})
    args = ['directive-change', '--epic', epic, '--root', str(ledger_dir)]
    if reject:
        args.append('--reject')
    out, err = io.StringIO(), io.StringIO()
    with mock.patch.dict(os.environ, env, clear=True), \
            mock.patch.object(td, '_open_tty', pty.opener), \
            redirect_stderr(err):
        code = td.main(args, out)
    return code, out.getvalue(), err.getvalue()


class _Release(_B1):
    """One child held for epic E-1's loosening (Merge Policy `manual` to
    `on-all-children-done`), episode recorded."""

    LOOSE = 'on-all-children-done'

    def setUp(self):
        super().setUp()
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge=self.LOOSE))
        self.dispatch()
        self.reap()
        self.step()
        self.assertTrue(self.held())
        self.notices()

    def person(self, **kw):
        return person(self, self.env.ledger_dir, **kw)

    def decisions(self):
        return [r for r in self.env.records() if r['kind'] == 'decision']

    def confirmed_notes(self):
        return [n for n in self.env.notes_of(f.TOPIC_DIRECTIVE_EFFECTIVE)
                if n['how'] == f.HOW_CONFIRMED]

    def restart(self):
        self.rec.stop()
        rec = self.env.recorder()
        self.sup._facts = self.rec = rec
        return rec


class Release(_Release):

    def test_confirm_releases_every_child_and_resumes(self):
        self.answer(OTHER, _got(merge=self.LOOSE))
        self.dispatch(OTHER)
        self.step()
        self.assertTrue(self.held(OTHER))
        episode, sha = self.rec.directive_pending_of(EPIC)
        code, out, _ = self.person()
        self.assertEqual(code, 0, out)
        self.assertIn('TERMINAL_DECISION=recorded', out)
        self.assertTrue(self.held() and self.held(OTHER))   # not yet
        self.step()
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertFalse(self.sup._control_holds.is_held(OTHER))
        (note,) = self.confirmed_notes()
        (decision,) = self.decisions()
        self.assertEqual((note['episode'], note['decision_seq'],
                          note['sha256']), (episode, decision['seq'], sha))
        self.assertEqual(decision['ext']['episode'], episode)
        self.assertEqual(decision['ext']['to'], sha)
        self.assertEqual(decision['ext']['request_by'], 'terminal')
        got = self.env.facts_file()
        self.assertEqual(got['CONTROL_DIRECTIVE_CONFIRMED'], '1')
        self.assertEqual(got['CONTROL_MERGE_POLICY'], self.LOOSE)
        self.assertTrue(any('a person confirmed' in t
                            for _tid, t in self.notices()))
        health = self.rec.directive_health()
        self.assertEqual((health['confirmed'], health['rejected']), (1, 0))
        # The next pass looks at nothing more and holds nothing again.
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertEqual(len(self.confirmed_notes()), 1)

    def test_merge_facts_carry_the_effective_directive(self):
        """Slice 6b-D: fleetd's merge reads the directive values the facts
        file carries (`directive_values`), from the index: the manifest's
        Merge Policy while the loosening waits, the confirmed one after."""
        got = self.rec.merge_facts(RTID)['directive']
        self.assertEqual((got['state'], got['merge_policy'], got['confirmed']),
                         (f.DIRECTIVE_VERIFIED, 'manual', False))
        self.assertEqual(orchestration._control_directive_merge(got),
                         (True, 'manual', False))
        code, out, _ = self.person()
        self.assertEqual(code, 0, out)
        self.step()
        got = self.rec.merge_facts(RTID)['directive']
        self.assertEqual((got['state'], got['merge_policy'], got['confirmed']),
                         (f.DIRECTIVE_VERIFIED, self.LOOSE, True))
        # Review of 6b-D (D-S1): confirmed, so the merge takes it over a
        # stricter value today's env file still holds (D9).
        self.assertEqual(orchestration._control_directive_merge(got),
                         (True, self.LOOSE, True))
        self.assertEqual(self.rec.merge_facts('TST-404')['directive'][
            'state'], f.DIRECTIVE_NONE)

    def test_reject_keeps_the_hold_and_sends_one_notice(self):
        code, out, _ = self.person(reject=True)
        self.assertEqual(code, 0, out)
        self.assertIn('ANSWER=reject', out)
        for _ in range(3):
            self.step()
        self.assertTrue(self.held())
        self.assertIsNotNone(self.rec.directive_pending_of(EPIC))
        told = [t for _tid, t in self.notices() if 'rejected' in t]
        self.assertEqual(len(told), 1)
        self.assertEqual(self.rec.directive_health()['rejected'], 1)
        self.assertEqual(self.confirmed_notes(), [])

    def test_confirm_after_reject_releases(self):
        self.person(reject=True)
        self.step()
        self.assertTrue(self.held())
        code, out, _ = self.person()
        self.assertEqual(code, 0, out)
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_a_later_reject_does_not_undo_a_confirm_that_took_effect(self):
        self.person()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        # Nothing pending now: the command finds nothing to reject.
        code, out, _ = self.person(reject=True, token='x')
        self.assertEqual(code, td.NOTHING_PENDING, out)
        rec = self.restart()
        rec.drain_once()
        entry = rec.directive_of(EPIC)
        self.assertTrue(entry['confirmed'])
        self.assertIsNone(entry['pending'])

    def test_a_past_confirm_of_the_same_fields_does_not_release(self):
        # P18. Episode 1 loosens to X and is confirmed; the tracker then
        # tightens back and loosens to X again: episode 2 has the same
        # content id, and the old confirm (ext.episode 1) does not count.
        self.person()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.answer(RTID, _got(merge='manual'))
        self.reap(gen=3)
        self.answer(RTID, _got(merge=self.LOOSE))
        self.reap(gen=4)
        self.step()
        self.assertTrue(self.held())
        for _ in range(2):
            self.step()
        self.assertTrue(self.held())
        self.assertEqual(len(self.confirmed_notes()), 1)
        code, out, _ = self.person()
        self.assertEqual(code, 0, out)
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertEqual(len(self.confirmed_notes()), 2)

    def test_a_confirm_shown_an_older_episode_of_the_same_fields(self):
        # The person was shown episode 1 (X); meanwhile the tracker went
        # back and to X again (episode 2, same content id). Their decision
        # lands after episode 2's note but names episode 1: not counted.
        old, sha = self.rec.directive_pending_of(EPIC)
        self.answer(RTID, _got(merge='manual'))
        self.reap(gen=3)
        self.answer(RTID, _got(merge=self.LOOSE))
        self.reap(gen=4)
        self.step()
        new, same = self.rec.directive_pending_of(EPIC)
        self.assertEqual(same, sha)
        self.assertGreater(new, old)
        from fleetd import content_id as cid
        pty = Pty(self)
        ledger = lg.Ledger(str(self.env.ledger_dir), log=lambda line: None)
        outcome = td.decide(
            ledger, EPIC, f.DIRECTIVE_REQUEST_TYPE,
            lambda: cid.compute(EPIC, f.DIRECTIVE_REQUEST_TYPE,
                                f.DIRECTIVE_REQUEST_SCHEME,
                                fetch=lambda *_: {'epic': EPIC,
                                                  'directive_sha256': sha},
                                display=False),
            f.DIRECTIVE_REQUEST_QUESTION, ['confirm', 'reject'], 'confirm',
            environ={}, opener=pty.opener, ext={'episode': old, 'to': sha})
        self.assertTrue(outcome.ok, outcome.code)
        self.assertGreater(outcome.record['seq'], new)
        self.step()
        self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.confirmed_notes(), [])

    def test_a_confirm_of_an_older_episode_releases_nothing(self):
        # The person confirms X; before fleetd's pass the tracker moves to
        # another looser record Z (a new episode): nothing is released.
        code, out, _ = self.person()
        self.assertEqual(code, 0, out)
        self.answer(RTID, _got(merge=self.LOOSE, branch='epic/other'))
        self.reap(gen=3)
        self.step()
        self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.confirmed_notes(), [])

    def test_a_held_child_stays_held_after_a_restart(self):
        self.restart().drain_once()
        self.step()
        self.assertTrue(self.held())

    def test_a_confirm_made_while_fleetd_was_down_releases(self):
        self.rec.stop()
        code, out, _ = self.person()
        self.assertEqual(code, 0, out)
        rec = self.env.recorder()
        self.sup._facts = self.rec = rec
        rec.drain_once()
        self.step()
        self.step()
        self.assertIsNone(rec.directive_pending_of(EPIC))
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertEqual(len(self.confirmed_notes()), 1)

    def test_a_faulted_ledger_holds_and_releases_nothing(self):
        self.person()
        self.rec.ledger.fault = 'TEST'
        self.rec.state = 'fault'
        self.step()
        self.assertTrue(self.held())
        self.assertIsNotNone(self.rec.directive_pending_of(EPIC))
        self.rec.ledger.fault = None
        self.rec.state = 'ok'
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_a_confirm_releases_an_epic_no_ticket_names_any_more(self):
        # The 6b-B1 known limit: the only child names another parent in the
        # tracker, so the epic is never fetched well again; a person's
        # confirm still ends the hold.
        self.env.tracker.answers[RTID] = _got(epic='E-9')
        self.interval = self.rec._directive_secs + 1
        self.env.clock.now += self.interval
        self.step()
        self.step()
        self.rec._directive_good.pop(EPIC, None)
        self.person()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_no_new_reader_while_the_head_moved_only_by_fleetd(self):
        self.step()
        with mock.patch.object(lg, 'open_reader',
                               wraps=lg.open_reader) as opened:
            for _ in range(3):
                self.step()
            self.assertEqual(opened.call_count, 0)
            self.person(reject=True)    # a record fleetd did not append
            opened.reset_mock()
            self.step()
            self.assertEqual(opened.call_count, 1)
            self.step()
            self.assertEqual(opened.call_count, 1)

    def test_flag_off_recorder_shape_skips_the_look(self):
        # A recorder with no `directive_decisions` (an older one): the step
        # runs as in 6b-B1.
        rec = self.rec

        class Old:
            def __getattr__(self, name):
                if name == 'directive_decisions':
                    raise AttributeError(name)
                return getattr(rec, name)
        self.sup._facts = Old()
        self.step()
        self.assertTrue(self.held())


class Branch(_Release):
    """Plan-6b 3.8: a confirmed change of Branch replaces the children's
    `branch` record (D3 revision 10, F24b)."""

    LOOSE = 'manual'
    OLD = {'ticket': 'feature/wil-7', 'base': 'epic/e-1',
           'integration': 'epic/e-1'}
    NEW = {'ticket': 'feature/wil-7', 'base': 'epic/e-2',
           'integration': 'epic/e-2'}
    PR = ('o/r', 5)

    def setUp(self):
        super(_Release, self).setUp()
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(branch='epic/e-2'))
        self.dispatch()
        with self.rec._lock:
            facts = self.rec.index.ticket(RTID)
            facts.branch = dict(self.OLD)
            # A worker line said the ticket now merges into the new branch
            # (kept, F24); its pull request read PR_BRANCH_CHANGED.
            f.keep_branch_changed(facts, dict(self.NEW))
            facts.pr_settled[self.PR] = f.PR_BRANCH_CHANGED
            facts.pr_settled[('o/r', 6)] = f.PR_UNKNOWN
            facts.pr_settled[('o/r', 7)] = f.PR_NOT_OPEN
        self.reap()
        self.step()
        self.assertTrue(self.held())
        self.notices()

    def read(self, head, base):
        return lambda repo, number, timeout: {
            'head': head, 'base': base, 'cross': False, 'state': 'OPEN'}

    def facts(self, rec=None):
        rec = rec or self.rec
        with rec._lock:
            return rec.index.ticket(RTID)

    def verify(self, facts, head='feature/wil-7', base='epic/e-2'):
        return f.verify_pr(*self.PR, facts.branch, facts.branch_changed,
                           read=self.read(head, base)).code

    def test_f24_a_branch_changed_pair_stays_until_confirmed(self):
        facts = self.facts()
        self.assertEqual(facts.branch, self.OLD)
        self.assertEqual(self.verify(facts), f.PR_BRANCH_CHANGED)
        self.step()
        self.assertEqual(self.facts().branch, self.OLD)
        self.assertEqual(self.facts().pr_settled[self.PR],
                         f.PR_BRANCH_CHANGED)

    def test_f24b_confirm_replaces_the_record_and_the_pair_verifies(self):
        self.person()
        self.step()
        facts = self.facts()
        self.assertEqual(facts.branch, self.NEW)
        self.assertIn(self.OLD, facts.branch_changed)
        self.assertNotIn(self.PR, facts.pr_settled)
        self.assertNotIn(('o/r', 6), facts.pr_settled)
        self.assertEqual(facts.pr_settled[('o/r', 7)], f.PR_NOT_OPEN)
        self.assertEqual(self.verify(facts), f.PR_VERIFIED)
        # A pull request on the old base is a changed pair now.
        self.assertEqual(self.verify(facts, base='epic/e-1'),
                         f.PR_BRANCH_CHANGED)
        (note,) = [n for n in self.env.notes_of(f.TOPIC)
                   if n['fact'] == f.FACT_BRANCH
                   and n['source'] == f.SOURCE_CONFIRMED]
        self.assertEqual(note['value'], self.NEW)
        self.assertEqual(note['from'], self.OLD)
        self.assertTrue(f.fact_ext_ok(note))
        self.assertEqual(self.rec.directive_health()['branch_replaced'], 1)
        # The rebuild follows the same rule (the first record of this test
        # was set in memory only, so the rebuild has the confirmed one).
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).branch, self.NEW)

    def test_f24c_a_baseline_changed_record_stays_after_a_replacement(self):
        base = {'ticket': 'feature/x', 'base': 'develop',
                'integration': ''}
        with self.rec._lock:
            facts = self.rec.index.ticket(RTID)
            facts.branch_changed.insert(0, dict(base))
            for n in range(f.BRANCH_CHANGED_LIMIT - 2):
                f.keep_branch_changed(facts, {'ticket': f'feature/f{n}',
                                              'base': 'develop',
                                              'integration': ''})
            self.assertEqual(len(facts.branch_changed),
                             f.BRANCH_CHANGED_LIMIT)
        self.person()
        self.step()
        facts = self.facts()
        self.assertEqual(facts.branch, self.NEW)
        self.assertIn(base, facts.branch_changed)
        # F24e: the cap of 8 holds; the old record is counted, not kept.
        self.assertEqual(len(facts.branch_changed), f.BRANCH_CHANGED_LIMIT)
        self.assertNotIn(self.OLD, facts.branch_changed)
        self.assertGreaterEqual(facts.branch_changed_over, 1)

    def test_a_confirm_that_keeps_the_branch_replaces_nothing(self):
        # A Merge Policy change alone (no Branch change): no record.
        with self.rec._lock:
            self.rec.index.ticket(RTID).branch = dict(self.OLD)
        self.answer(RTID, _got(branch='epic/e-1',
                               merge='on-all-children-done'))
        self.reap(gen=3)
        self.step()
        self.person()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertEqual(self.facts().branch, self.OLD)
        self.assertEqual([n for n in self.env.notes_of(f.TOPIC)
                          if n['source'] == f.SOURCE_CONFIRMED], [])

    def test_a_removed_directive_replaces_nothing(self):
        self.answer(RTID, _got(state='absent'))
        self.reap(gen=3)
        self.step()
        self.person()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertEqual(self.facts().branch, self.OLD)

    # Review of 6b-C, C-M1, C-S2: every child the index holds is replaced,
    # done epochs (a deferred merge reads them) and held children after a
    # restart included.

    def _first_sight_in_ledger(self):
        """Put the OLD branch record in the ledger as a first-sight note
        (setUp set it in memory only), so a rebuild has it."""
        with self.rec._lock:
            facts = self.rec.index.ticket(RTID)
            ext = {'ticket': RTID, 'fact': f.FACT_BRANCH,
                   'value': dict(self.OLD), 'from': None,
                   'source': 'first-sight', 'generation': None,
                   'position': None, 'epoch': facts.epoch}
        self.rec._queue_job(f.Job('note', RTID, {'topic': f.TOPIC,
                                                 'ext': ext}))
        self.rec.drain_once()

    def _old_and_new_base(self, facts):
        self.assertEqual(facts.branch, self.NEW)
        self.assertEqual(self.verify(facts, base='epic/e-1'),
                         f.PR_BRANCH_CHANGED)
        self.assertEqual(self.verify(facts), f.PR_VERIFIED)

    def test_cm1_a_done_child_with_a_deferred_merge_is_replaced(self):
        # The child's run finished before the person confirms; its merge
        # is deferred and reads the done epoch's record.
        self._first_sight_in_ledger()
        self.rec.terminal(RTID, 2, 'done')
        self.rec.drain_once()
        self.assertNotIn(RTID, self.rec._active)
        self.person()
        self.step()
        self._old_and_new_base(self.facts())
        self.assertEqual(self.rec.merge_facts(RTID)['branch'], self.NEW)
        self.assertEqual(self.rec.directive_health()['branch_replaced'], 1)
        # The rebuild agrees.
        rec = self.restart()
        rec.drain_once()
        self._old_and_new_base(self.facts(rec))

    def test_cm1_a_held_child_after_a_restart_is_replaced(self):
        self._first_sight_in_ledger()
        rec = self.restart()
        rec.drain_once()
        self.assertNotIn(RTID, rec._active)
        self.assertEqual(self.facts(rec).branch, self.OLD)
        self.step()
        self.person()
        self.step()
        self._old_and_new_base(self.facts(rec))
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        rec = self.restart()
        rec.drain_once()
        self._old_and_new_base(self.facts(rec))

    def test_cs1_a_crash_between_the_two_appends_keeps_the_replacement(self):
        # Review of 6b-C, C-S1: only the first record the confirm queued
        # is appended, then fleetd stops without the rest (a note job is
        # not kept in the pending file).
        self._first_sight_in_ledger()
        self.person()
        with self.rec._lock:
            before = len(self.rec._jobs)
        self.assertEqual(self.rec.directive_decisions()['confirmed'], [EPIC])
        with self.rec._lock:
            queued = list(self.rec._jobs)[before:]
            self.assertGreaterEqual(len(queued), 2)
            for job in queued[1:]:
                self.rec._jobs.remove(job)
        self.rec.drain_once()
        rec = self.restart()
        rec.drain_once()
        self.step()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self._old_and_new_base(self.facts(rec))
        self.assertEqual(len(self.confirmed_notes()), 1)
        self.assertEqual(len([n for n in self.env.notes_of(f.TOPIC)
                              if n['source'] == f.SOURCE_CONFIRMED]), 1)
        rec = self.restart()
        rec.drain_once()
        self._old_and_new_base(self.facts(rec))


    # Round R of the 6b review.

    def _replaced_notes(self):
        return [n for n in self.env.notes_of(f.TOPIC)
                if n['source'] == f.SOURCE_CONFIRMED]

    def test_r_s1_a_confirm_of_the_old_epic_is_not_a_moved_tickets(self):
        # The reviewer's scenario: the ticket is re-parented to E-9 (its
        # link stays E-1, plan-6b 3.10), then a person confirms E-1's
        # loosening. The ticket keeps its branch record and reads E-1's
        # values unconfirmed (the stricter rule); the facts file and the
        # merge say so. A rebuild agrees.
        self._first_sight_in_ledger()
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'), _got(
            branch='epic/e-2'))
        self.reap(gen=3)
        self.assertEqual(self.facts().directive_parent, 'E-9')
        self.person()
        self.step()
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.assertEqual(self.facts().branch, self.OLD)
        self.assertEqual(self._replaced_notes(), [])
        self.assertEqual(self.rec.directive_health()['branch_skipped'], 1)
        values = self.rec.merge_facts(RTID)['directive']
        self.assertEqual((values['confirmed'], values['epic'],
                          values['parent'], values['merge_policy']),
                         (False, EPIC, 'E-9', 'manual'))
        self.assertEqual(self.env.facts_file()['CONTROL_DIRECTIVE_CONFIRMED'],
                         '0')
        # fleetd's merge: unconfirmed, so the stricter of today's and E-1's.
        self.assertEqual(orchestration._control_directive_merge(values),
                         (True, 'manual', False))
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).directive_parent, 'E-9')
        self.assertEqual(self.facts(rec).branch, self.OLD)
        self.assertFalse(rec.merge_facts(RTID)['directive']['confirmed'])

    def test_r_s1_a_fetch_of_the_linked_epic_again_ends_the_move(self):
        self.answer(RTID, _got(epic='E-9'), _got(branch='epic/e-2'))
        self.reap(gen=3)
        self.person()
        self.step()
        self.assertFalse(self.rec.merge_facts(RTID)['directive']['confirmed'])
        self.reap(gen=4)
        self.assertIsNone(self.facts().directive_parent)
        values = self.rec.merge_facts(RTID)['directive']
        self.assertEqual((values['confirmed'], values['parent']),
                         (True, EPIC))
        # A lost parent: the confirm counts too.
        self.answer(RTID, _got('no-parent'))
        self.reap(gen=5)
        self.assertEqual(self.facts().directive_parent, '')
        self.assertTrue(self.rec.merge_facts(RTID)['directive']['confirmed'])

    def test_n1_a_record_of_another_branch_is_left_alone(self):
        # A `--branch hotfix/x` run: its record is not the old Branch's.
        hotfix = {'ticket': 'feature/wil-7', 'base': 'hotfix/x',
                  'integration': 'hotfix/x'}
        with self.rec._lock:
            self.rec.index.ticket(RTID).branch = dict(hotfix)
        self.person()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertEqual(self.facts().branch, hotfix)
        self.assertEqual(self._replaced_notes(), [])
        self.assertEqual(self.rec.directive_health()['branch_skipped'], 1)

    def test_n1_a_done_and_merged_epoch_is_left_alone(self):
        self._first_sight_in_ledger()
        self.rec.terminal(RTID, 2, 'done')
        self.rec.line_written(RTID, cl.MERGE_ATTEMPT,
                              'META|pr-auto-merge|done|o/r#5',
                              {'generation': 2})
        self.rec.drain_once()
        self.person()
        self.step()
        self.assertEqual(self.facts().branch, self.OLD)
        self.assertEqual(self._replaced_notes(), [])
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).branch, self.OLD)

    def test_n1_a_merge_of_an_earlier_epoch_does_not_count(self):
        self._first_sight_in_ledger()
        with self.rec._lock:
            self.rec.index.ticket(RTID).floor_gen = 2
        self.rec.terminal(RTID, 3, 'done')
        self.rec.line_written(RTID, cl.MERGE_ATTEMPT,
                              'META|pr-auto-merge|done|o/r#5',
                              {'generation': 2})
        self.rec.drain_once()
        self.person()
        self.step()
        self.assertEqual(self.facts().branch, self.NEW)

    def test_n2_a_crash_then_a_put_back_keeps_the_old_record(self):
        # Review of 6b-D fixes, N2: only the confirm's branch note is
        # appended, then fleetd stops; the tracker is put back before it
        # starts again. The rebuild does not apply the branch note (no
        # effective note of its decision), so the record stays the old
        # one, as the effective directive (the old one) says.
        self._first_sight_in_ledger()
        self.person()
        with self.rec._lock:
            before = len(self.rec._jobs)
        self.assertEqual(self.rec.directive_decisions()['confirmed'], [EPIC])
        with self.rec._lock:
            queued = list(self.rec._jobs)[before:]
            for job in queued[1:]:
                self.rec._jobs.remove(job)
        self.rec.drain_once()
        self.assertEqual(len(self._replaced_notes()), 1)
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).branch, self.OLD)
        self.assertIsNotNone(rec.directive_pending_of(EPIC))
        # The put-back is fetched before the confirm is taken up again.
        with mock.patch.object(rec, 'directive_decisions',
                               return_value=None):
            self.answer(RTID, _got())
            rec.first_dispatch(RTID, 3, self.env.obs([], whole=True))
            rec.drain_once()
            self.assertIsNone(rec.directive_pending_of(EPIC))
            self.step()
        self.assertEqual(self.confirmed_notes(), [])
        self.assertEqual(self.facts(rec).branch, self.OLD)
        self.assertEqual(rec.merge_facts(RTID)['branch'], self.OLD)
        self.assertEqual(self.verify(self.facts(rec), base='epic/e-1'),
                         f.PR_VERIFIED)
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).branch, self.OLD)


    # Round R2 of the 6b review.

    def _parents_noted(self):
        return [(n['from_epic'], n['to_epic'])
                for n in self.env.notes_of(f.TOPIC_DIRECTIVE_PARENT)]

    def test_r2_m1_a_repeat_move_is_noted_so_the_rebuild_agrees(self):
        # R2-M1, the reviewer's probe: E-1 -> E-9 -> no parent -> E-9
        # again. The second move to E-9 is a note too (the notice is not
        # repeated), so the rebuild ends on E-9, and a confirm of E-1 does
        # not count for the ticket after a restart.
        self._first_sight_in_ledger()
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'))
        self.reap(gen=3)
        self.answer(RTID, _got('no-parent'))
        self.reap(gen=4)
        self.notices()
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'),
                    _got(branch='epic/e-2'))
        self.reap(gen=5)
        self.assertEqual(self.facts().directive_parent, 'E-9')
        self.assertEqual(self._parents_noted(),
                         [(EPIC, 'E-9'), (EPIC, ''), (EPIC, 'E-9')])
        # The notice of the move to E-9 is not repeated.
        self.assertEqual([n for n in self.notices() if 'E-9' in str(n)], [])
        # The same parent again writes nothing.
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'))
        self.reap(gen=6)
        self.assertEqual(len(self._parents_noted()), 3)
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).directive_parent, 'E-9')
        self.assertFalse(rec.merge_facts(RTID)['directive']['confirmed'])
        self.person()
        self.step()
        self.assertIsNone(rec.directive_pending_of(EPIC))
        self.assertEqual(self.facts(rec).branch, self.OLD)
        self.assertEqual(self._replaced_notes(), [])
        values = rec.merge_facts(RTID)['directive']
        self.assertEqual((values['confirmed'], values['parent']),
                         (False, 'E-9'))
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).directive_parent, 'E-9')
        self.assertEqual(self.facts(rec).branch, self.OLD)
        self.assertFalse(rec.merge_facts(RTID)['directive']['confirmed'])

    def test_r2_m1_a_move_of_an_earlier_epoch_does_not_hide_this_ones(self):
        # The cross-epoch variant: the move E-1 -> E-9 was noted in the
        # first epoch; the next epoch links E-1 again and the ticket moves
        # to E-9 again. That move is a note too.
        self._first_sight_in_ledger()
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'))
        self.reap(gen=3)
        self.rec.terminal(RTID, 3, 'done')
        self.rec.drain_once()
        self.answer(RTID, _got(branch='epic/e-2'))
        self.dispatch(gen=4)
        self.assertEqual(self.facts().epoch, 1)
        self.assertIsNone(self.facts().directive_parent)
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'),
                    _got(branch='epic/e-2'))
        self.reap(gen=5)
        self.assertEqual(self.facts().directive_parent, 'E-9')
        self.assertEqual(self._parents_noted(),
                         [(EPIC, 'E-9'), (EPIC, 'E-9')])
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).epoch, 1)
        self.assertEqual(self.facts(rec).directive_parent, 'E-9')
        self.assertFalse(rec.merge_facts(RTID)['directive']['confirmed'])
        self.person()
        self.step()
        self.assertFalse(rec.merge_facts(RTID)['directive']['confirmed'])
        self.assertEqual(self._replaced_notes(), [])

    def test_r2_na_a_waiting_note_of_a_moved_ticket_is_not_applied(self):
        # N-a: only the confirm's branch note is appended, then fleetd
        # stops; after the restart the ticket's fetch names E-9 before the
        # confirm is taken up again. The waiting note is not applied when
        # the effective note comes (the ticket's parent is another epic),
        # live and at the rebuild.
        self._first_sight_in_ledger()
        self.person()
        with self.rec._lock:
            before = len(self.rec._jobs)
        self.assertEqual(self.rec.directive_decisions()['confirmed'], [EPIC])
        with self.rec._lock:
            queued = list(self.rec._jobs)[before:]
            for job in queued[1:]:
                self.rec._jobs.remove(job)
        self.rec.drain_once()
        self.assertEqual(len(self._replaced_notes()), 1)
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).branch, self.OLD)
        with mock.patch.object(rec, 'directive_decisions',
                               return_value=None):
            self.answer(RTID, _got(epic='E-9', branch='epic/e-9'))
            rec.first_dispatch(RTID, 3, self.env.obs([], whole=True))
            rec.drain_once()
        self.assertEqual(self.facts(rec).directive_parent, 'E-9')
        self.step()
        self.assertIsNone(rec.directive_pending_of(EPIC))
        self.assertEqual(len(self.confirmed_notes()), 1)
        self.assertEqual(self.facts(rec).branch, self.OLD)
        rec = self.restart()
        rec.drain_once()
        self.assertEqual(self.facts(rec).branch, self.OLD)
        with rec._lock:
            self.assertEqual(dict(rec.index.branch_waiting), {})

    # Round R3 of the 6b review.

    def _live_and_rebuild_agree(self, parent, branch):
        """The live index and one rebuilt from the ledger as it stands
        (without stopping the live recorder) name the same parent and
        branch record."""
        self.rec.drain_once()
        index = f.FactsIndex()
        for record in lg.open_reader(str(self.env.ledger_dir)).records:
            index.add(record)
        for facts in (self.facts(), index.tickets.get(RTID)):
            self.assertEqual(facts.directive_parent, parent)
            self.assertEqual(facts.branch, branch)

    def test_r3_m1_a_move_back_to_the_link_is_noted_so_the_rebuild_agrees(
            self):
        # R3-M1, the reviewer's probe: E-1 -> E-9 -> E-1 again, then a
        # person confirms E-1's loosening and fleetd restarts. The move
        # back is a note (`to_epic` equal to `from_epic`) with no notice,
        # so the rebuild ends on the link (parent None), the waiting
        # confirmed branch note is applied on both paths, and a pull
        # request on the new base verifies.
        self._first_sight_in_ledger()
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'))
        self.reap(gen=3)
        self.assertEqual(self.facts().directive_parent, 'E-9')
        self._live_and_rebuild_agree('E-9', self.OLD)
        self.notices()
        self.answer(RTID, _got(branch='epic/e-2'))
        self.reap(gen=4)
        self.assertIsNone(self.facts().directive_parent)
        self.assertEqual(self._parents_noted(),
                         [(EPIC, 'E-9'), (EPIC, EPIC)])
        # No notice for the move back.
        self.assertEqual([n for n in self.notices() if 'parent' in str(n)],
                         [])
        # The same link again writes nothing more.
        self.answer(RTID, _got(branch='epic/e-2'))
        self.reap(gen=5)
        self.assertEqual(len(self._parents_noted()), 2)
        self._live_and_rebuild_agree(None, self.OLD)
        self.assertFalse(self.rec.merge_facts(RTID)['directive']['confirmed'])
        self.person()
        self.step()
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.assertEqual(len(self._replaced_notes()), 1)
        self._live_and_rebuild_agree(None, self.NEW)
        self.assertTrue(self.rec.merge_facts(RTID)['directive']['confirmed'])
        rec = self.restart()
        rec.drain_once()
        self.assertIsNone(self.facts(rec).directive_parent)
        self.assertTrue(rec.merge_facts(RTID)['directive']['confirmed'])
        self._old_and_new_base(self.facts(rec))
        # The next fetch of the link changes nothing.
        with mock.patch.object(rec, 'directive_decisions',
                               return_value=None):
            self.answer(RTID, _got(branch='epic/e-2'))
            rec.first_dispatch(RTID, 6, self.env.obs([], whole=True))
            rec.drain_once()
        self.assertEqual(len(self._parents_noted()), 2)
        self._live_and_rebuild_agree(None, self.NEW)
        self.assertTrue(rec.merge_facts(RTID)['directive']['confirmed'])
        self.assertEqual(self.verify(self.facts(rec)), f.PR_VERIFIED)

    def test_r3_m1_a_malformed_fetch_of_the_link_ends_the_move_too(self):
        self._first_sight_in_ledger()
        self.answer(RTID, _got(epic='E-9', branch='epic/e-9'))
        self.reap(gen=3)
        self.answer(RTID, _malformed())
        self.reap(gen=4)
        self.assertIsNone(self.facts().directive_parent)
        self.assertEqual(self._parents_noted(),
                         [(EPIC, 'E-9'), (EPIC, EPIC)])
        rec = self.restart()
        rec.drain_once()
        self.assertIsNone(self.facts(rec).directive_parent)

    def test_r3_m1_a_note_back_of_another_link_is_not_applied(self):
        # A move back names its own link; a rebuild applies it only while
        # the epoch's link is that epic.
        with self.rec._lock:
            facts = self.rec.index.ticket(RTID)
            facts.directive_parent = 'E-9'
        self.rec.index.apply_directive_parent(
            {'ticket': RTID, 'from_epic': 'E-5', 'to_epic': 'E-5',
             'generation': 1})
        self.assertEqual(self.facts().directive_parent, 'E-9')
        self.rec.index.apply_directive_parent(
            {'ticket': RTID, 'from_epic': EPIC, 'to_epic': EPIC,
             'generation': 1})
        self.assertIsNone(self.facts().directive_parent)


class FactNote(unittest.TestCase):
    """The `confirmed` source is for `branch` notes only."""

    def ext(self, **kw):
        ext = {'ticket': RTID, 'fact': f.FACT_BRANCH,
               'value': dict(Branch.NEW), 'from': dict(Branch.OLD),
               'source': f.SOURCE_CONFIRMED, 'generation': None,
               'position': None, 'epoch': 0, 'intent': 'a' * 32}
        ext.update(kw)
        return ext

    def test_confirmed_is_for_branch_only(self):
        self.assertTrue(f.fact_ext_ok(self.ext()))
        self.assertTrue(f.fact_ext_ok(self.ext(decision_seq=9)))
        self.assertFalse(f.fact_ext_ok(self.ext(decision_seq='9')))
        self.assertFalse(f.fact_ext_ok(self.ext(
            fact=f.FACT_MODE, value='auto', **{'from': None})))
        bad = self.ext()
        bad['source'] = 'boundary'
        bad['decision_seq'] = 9
        self.assertFalse(f.fact_ext_ok(bad))

    @staticmethod
    def effective(decision_seq, how=f.HOW_CONFIRMED):
        fields = {'branch': 'epic/e-2', 'merge_policy': 'manual',
                  'uat_policy': 'per-ticket'}
        ext = {'epic': EPIC, 'present': True, 'fields': fields, 'extra': {},
               'sha256': f.directive_hash(True, fields), 'how': how}
        if how == f.HOW_CONFIRMED:
            ext.update(episode=1, decision_seq=decision_seq)
        return ext

    def test_an_index_replays_it(self):
        # Round R (N2): the confirmed note waits for the effective note of
        # its decision, then applies.
        index = f.FactsIndex()
        first = self.ext(source='first-sight', value=dict(Branch.OLD),
                         **{'from': None})
        index.add({'kind': 'note', 'topic': f.TOPIC, 'ext': first, 'seq': 1})
        facts = index.ticket(RTID)
        facts.pr_settled[('o/r', 1)] = f.PR_UNKNOWN
        index.add({'kind': 'note', 'topic': f.TOPIC,
                   'ext': self.ext(decision_seq=9), 'seq': 2})
        self.assertEqual(facts.branch, Branch.OLD)
        index.add({'kind': 'note', 'topic': f.TOPIC_DIRECTIVE_EFFECTIVE,
                   'ext': self.effective(9), 'seq': 3})
        self.assertEqual(facts.branch, Branch.NEW)
        self.assertEqual(facts.branch_changed, [Branch.OLD])
        self.assertEqual(facts.pr_settled, {})
        self.assertEqual(index.branch_waiting, {})
        # A plain later record still does not replace the first.
        index.add({'kind': 'note', 'topic': f.TOPIC, 'ext': self.ext(
            source='boundary', value=dict(Branch.OLD)), 'seq': 4})
        self.assertEqual(facts.branch, Branch.NEW)

    def test_n2_no_matching_effective_note_applies_nothing(self):
        """Round R (N2): a confirmed note with no decision seq, or whose
        decision's effective note never came (a crash, then a put-back),
        or came for another decision, never replaces the record."""
        index = f.FactsIndex()
        first = self.ext(source='first-sight', value=dict(Branch.OLD),
                         **{'from': None})
        index.add({'kind': 'note', 'topic': f.TOPIC, 'ext': first, 'seq': 1})
        facts = index.ticket(RTID)
        index.add({'kind': 'note', 'topic': f.TOPIC, 'ext': self.ext(),
                   'seq': 2})
        index.add({'kind': 'note', 'topic': f.TOPIC,
                   'ext': self.ext(decision_seq=9), 'seq': 3})
        index.add({'kind': 'note', 'topic': f.TOPIC_DIRECTIVE_EFFECTIVE,
                   'ext': self.effective(10), 'seq': 4})
        index.add({'kind': 'note', 'topic': f.TOPIC_DIRECTIVE_EFFECTIVE,
                   'ext': self.effective(None, how=f.HOW_TIGHTENED),
                   'seq': 5})
        self.assertEqual(facts.branch, Branch.OLD)
        self.assertEqual(list(index.branch_waiting), [9])


if __name__ == '__main__':
    unittest.main()


class ReviewD(_B1):
    """Review of 6b-D (D-S3): a person's confirm of UAT Policy `epic`
    survives a later tightening of another field, in fleetd's memory, the
    facts file, the ledger rebuild and the bash reader."""

    OACD = 'on-all-children-done'

    def person(self, **kw):
        return person(self, self.env.ledger_dir, **kw)

    def bash_uat(self, today):
        lib = (Path(__file__).resolve().parents[3] / 'ticket-auto-pipeline'
               / 'lib')
        env = {k: v for k, v in os.environ.items()
               if not k.startswith('CONTROL_')}
        env.update(FLEET_CONTROL_FACTS_DIR=str(self.env.facts_dir),
                   REPOS_ROOT=str(self.env.repos))
        out = subprocess.run(
            ['bash', '-c', 'source "$1/branch-resolve.sh" && '
             'branch_cf_uat_policy "$2" "$3"', '_', str(lib), RTID, today],
            env=env, capture_output=True, text=True, timeout=30, check=True)
        return out.stdout.strip()

    def test_ds3_confirmed_uat_epic_survives_a_merge_tightening(self):
        _manifest(self.env, merge=self.OACD, uat='per-ticket')
        self.answer(RTID, _got(merge=self.OACD),
                    _got(merge=self.OACD, uat='epic'),
                    _got(merge='manual', uat='epic'))
        self.dispatch()
        self.reap()
        self.step()
        self.assertTrue(self.held())
        code, out, _ = self.person()
        self.assertEqual(code, 0, out)
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        got = self.env.facts_file()
        self.assertEqual((got['CONTROL_UAT_POLICY'],
                          got['CONTROL_DIRECTIVE_CONFIRMED']), ('epic', '1'))
        self.reap(gen=3)
        (tight,) = [n for n in self.env.notes_of(f.TOPIC_DIRECTIVE_EFFECTIVE)
                    if n['how'] == f.HOW_TIGHTENED]
        self.assertEqual(tight['fields']['merge_policy'], 'manual')
        got = self.env.facts_file()
        self.assertEqual((got['CONTROL_DIRECTIVE_STATE'],
                          got['CONTROL_MERGE_POLICY'],
                          got['CONTROL_UAT_POLICY'],
                          got['CONTROL_DIRECTIVE_CONFIRMED']),
                         (f.DIRECTIVE_VERIFIED, 'manual', 'epic', '1'))
        # The bash reader: the env file's (and the manifest's) per-ticket
        # does not park the children in UAT.
        self.assertEqual(self.bash_uat('per-ticket'), 'epic')
        # The ledger rebuild agrees.
        self.rec.stop()
        again = self.env.recorder()
        again.drain_once()
        values = again.merge_facts(RTID)['directive']
        self.assertEqual((values['uat_policy'], values['merge_policy'],
                          values['confirmed']), ('epic', 'manual', True))
