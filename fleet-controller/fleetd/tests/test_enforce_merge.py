"""fleetd's own merge in a managed deployment (control-enforcement, slice
E2a): it waits while fleetd is not ready or a question is open, and is made
when that is settled, however long it took and also after a restart.

The supervisor, the merge rule and the pipeline's scripts are real
(`test_auto_merge_supervisor._Base`); `gh` is a stub and the recorder a
stand-in that keeps fleetd's lines, as the ledger does.
"""

import json
import os
import sys
import time
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import post_dispatch  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import test_auto_merge_supervisor as am  # noqa: E402

TID = am.TID
DAY = 86400
MERGE = 'pr merge 12 --repo acme/web --squash --auto'


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Recorder(am._Facts):
    """The recorder of a managed deployment as the merge asks it."""

    def __init__(self):
        super().__init__()
        self.question = 'none'
        self.settled = True
        self.good = True

    def usable(self):
        return self.loaded and self.good

    def settle(self, tid, timeout=2.0):
        return self.settled

    def spawn_recorded(self, tid, step, generation):
        return True

    def open_of(self, tid):
        return self.question


class _Managed(am._Base):
    deployment = m.MANAGED
    _ticket_args = {'case': 'multi-repo'}

    def setUp(self):
        super().setUp()
        self.facts = _Recorder()
        self.facts.verified.add(('acme/web', 12))
        self.check = m.self_check()
        sup_mod._control_lines.install(
            lambda tid, kind, line, extra: self.facts.line_written(
                tid, kind, line, extra),
            lambda tid, kind: self.facts.line_notes(tid, kind))
        self.addCleanup(sup_mod._control_lines.uninstall)
        env = mock.patch.dict(os.environ, {
            'FLEET_PIPELINE_LOG_DIR': str(self.tickets / 'logs')})
        env.start()
        self.addCleanup(env.stop)
        self.posted = []
        self._start()
        self._ticket(**self._ticket_args)
        # Where the preamble writes the ticket's env file.
        (self.root / 'scratch' / f'ticket-auto-{TID}-env.sh').write_text(
            self.env_file.read_text())
        self.pr_json.write_text(json.dumps(
            {'headRefName': 'feat', 'state': 'OPEN', 'baseRefName': 'main',
             'isCrossRepository': False, 'comments': []}))

    def _spawn_review(self):
        # The review worker is not what these tests are about.
        with mock.patch.object(self.sup, '_enforce_guard'):
            super()._spawn_review()

    def _start(self):
        """A fleetd that has just started."""
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'again.pid'))
        self.sup._deployment = self.deployment
        self.sup._self_check = self.check
        self.sup._control_holds = types.SimpleNamespace(state_refused='')
        self.sup._facts = self.facts
        self.sup._notify_control = (
            lambda tid, text: self.posted.append(text) or True)

    def _merges(self):
        return self._gh_calls('pr merge')

    def _resume(self):
        am.OffLockTest._resume(self)

    def _pass(self, now):
        self.sup._merge_deferred_pass(now=now)

    def _queue(self):
        return [e['reason'] for e in
                sup_mod._read_queue_entries(self.state_dir)]


class NotReady(_Managed):
    """M4, the first half: the self-check fails at the merge."""

    def _refused(self):
        self.check.passed = False
        self._reap()
        self.assertEqual(self._gh_calls('pr '), [])
        self.assertIn('|META|pr-auto-merge|skip|NOT_READY: ', self._log())

    def test_merged_with_no_person_when_it_passes_again(self):
        self._refused()
        record = post_dispatch.open_for(self.state_dir, TID)
        self.assertTrue(record['merge_waits'])
        self.assertTrue(post_dispatch.pending(record))
        self.assertEqual(self._queue(), ['merge-waits'])
        self.check.passed = True                  # ten minutes later
        self._resume()
        self.assertEqual(self._merges(), [MERGE])
        self.assertIn('|META|pr-auto-merge|done|12', self._log())
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_also_after_a_restart_and_after_a_month(self):
        self._refused()
        self._start()
        record = post_dispatch.open_for(self.state_dir, TID)
        old = '2026-01-01T00:00:00Z'
        record['opened_at'] = record['merge_waits'] = old
        post_dispatch._write(self.state_dir, TID, record)
        self.assertEqual(post_dispatch.stale_reason(record), '')
        self.check.passed = True
        self._resume()
        self.assertEqual(self._merges(), [MERGE])

    def test_every_other_old_record_is_still_too_old(self):
        self._refused()
        record = post_dispatch.open_for(self.state_dir, TID)
        record['opened_at'] = '2026-01-01T00:00:00Z'
        del record['merge_waits']
        self.assertIn('it was opened ', post_dispatch.stale_reason(record))

    def test_one_notice_a_day(self):
        self._refused()
        now = time.time()
        for hour in range(0, 73):
            self._pass(now + hour * 3600)
        self.assertEqual(len(self.posted), 3)
        self.assertIn('NOT_READY', self.posted[0])
        self.assertIn('waited for 24h', self.posted[0])
        self.assertIn('waited for 72h', self.posted[2])
        self._start()                             # a restart repeats none
        self._pass(now + 73 * 3600)
        self.assertEqual(len(self.posted), 3)
        self._pass(now + 96 * 3600)
        self.assertEqual(len(self.posted), 4)

    def test_not_ready_between_the_read_and_the_merge_call(self):
        """The answer is asked once more directly before the call."""
        real = orchestration.read_pr_live

        def live(*args, **kwargs):
            self.check.passed = False
            return real(*args, **kwargs)
        with mock.patch.object(orchestration, 'read_pr_live', live):
            self._reap()
        self.assertEqual(self._merges(), [])
        self.assertIn('skip|NOT_READY: ', self._log())
        self.check.passed = True
        self._resume()
        self.assertEqual(self._merges(), [MERGE])

    def test_a_looser_directive_seen_during_the_read(self):
        self.facts.directive_merge_pending = lambda tid: None
        real = orchestration.read_pr_live

        def live(*args, **kwargs):
            self.facts.directive_merge_pending = lambda tid: (
                'EPIC-1', 'one', 'sha')
            return real(*args, **kwargs)
        with mock.patch.object(orchestration, 'read_pr_live', live):
            self._reap()
        self.assertEqual(self._merges(), [])
        self.assertIn('skip|DIRECTIVE_CHANGED: ', self._log())

    def test_the_recorder_is_busy_with_the_ticket(self):
        self.facts.settled = False
        self._reap()
        self.assertEqual(self._merges(), [])
        self.facts.settled = True
        self._resume()
        self.assertEqual(self._merges(), [MERGE])

    def test_an_error_while_asking_is_no(self):
        ctx = {'enforce_merge': mock.Mock(side_effect=RuntimeError('x'))}
        self.assertEqual(orchestration.enforced_merge_skip(ctx).code,
                         'NOT_READY')


class BadFile(NotReady):
    """A deployment file that cannot be trusted: the same."""

    def _spawn_review(self):
        self.sup._deployment = m.TWO_USER
        super()._spawn_review()
        self.sup._deployment = m.BAD

    def test_merged_with_no_person_when_it_passes_again(self):
        self._reap()
        self.assertEqual(self._gh_calls('pr '), [])
        self.assertEqual(self._queue(), ['merge-waits'])
        self.sup._deployment = m.MANAGED          # repaired, restarted
        self._resume()
        self.assertEqual(self._merges(), [MERGE])

    test_also_after_a_restart_and_after_a_month = None
    test_not_ready_between_the_read_and_the_merge_call = None
    test_a_looser_directive_seen_during_the_read = None
    test_the_recorder_is_busy_with_the_ticket = None


class QuestionOpen(_Managed):
    """M4, the second half: a question is open at the merge."""

    def setUp(self):
        super().setUp()
        self.facts.question = 'some'
        self._reap()
        self.assertEqual(self._merges(), [])

    def test_answered_after_three_days_it_is_merged(self):
        self.assertIn('|META|pr-auto-merge|skip|QUESTION_OPEN: ',
                      self._log())
        self.assertIn('deferred: an open question waits for a person',
                      self._log())
        now = time.time()
        lines = self._log().count('|META|pr-auto-merge|')
        for hour in range(1, 73):
            self._pass(now + hour * 3600)
        self.assertEqual(self._merges(), [])
        self.assertIn(TID, self.sup._merge_deferred)
        # One notice a day and no line of its own for each try.
        self.assertEqual(len(self.posted), 3)
        self.assertIn('QUESTION_OPEN', self.posted[0])
        self.assertNotIn('left for a person', self._log())
        self.assertEqual(self._log().count('|META|pr-auto-merge|'), lines)
        self.facts.question = 'none'
        self._pass(now + 73 * 3600)
        self.assertEqual(self._merges(), [MERGE])
        self.assertNotIn(TID, self.sup._merge_deferred)

    def _back_date(self, days):
        """The ledger's merge notes, as written that many days ago."""
        at = time.strftime('%Y-%m-%dT%H:%M:%SZ',
                           time.gmtime(time.time() - days * DAY))
        for note in self.facts.lines[TID]:
            note['at'] = at

    def test_also_after_a_restart(self):
        self._back_date(30)
        self._start()
        self._pass(time.time())
        self.assertIn(TID, self.sup._merge_deferred)
        self.assertNotIn('left for a person', self._log())
        self.facts.question = 'none'
        self._pass(time.time() + 3600)
        self.assertEqual(self._merges(), [MERGE])

    def test_answered_while_fleetd_was_down(self):
        self._back_date(30)
        self.facts.question = 'none'
        self._start()
        self._pass(time.time())
        self.assertEqual(self._merges(), [MERGE])

    def test_the_age_of_the_next_answer_starts_with_it(self):
        """Three days of a question, then a pull request fleetd cannot
        verify: that one has its whole day, and no more."""
        self.facts.verified.clear()
        self.facts.question = 'none'
        now = time.time() + 3 * DAY
        # The question was still open an hour ago.
        self.sup._merge_deferred[TID]['next'] = 0
        self._pass(now)
        self.assertIn(TID, self.sup._merge_deferred)
        self.assertTrue(self.sup._merge_deferred[TID]['last'].startswith(
            'PR_UNVERIFIED'))
        self._pass(now + DAY - 60)
        self.assertIn(TID, self.sup._merge_deferred)
        self._pass(now + DAY + 900)
        self.assertNotIn(TID, self.sup._merge_deferred)
        self.assertIn('left for a person', self._log())

    def test_not_known_is_open(self):
        self.facts.question = 'unknown'
        self._pass(time.time() + 3600)
        self.assertEqual(self._merges(), [])

    def test_the_run_of_notes_starts_again_at_such_an_answer(self):
        def note(code, at, kind='skip'):
            line = (f'META|pr-auto-merge|skip|{code}: x' if kind == 'skip'
                    else 'META|pr-auto-merge|info|deferred: x')
            return {'line': line, 'generation': 1,
                    'at': f'2026-01-0{at}T00:00:00Z'}
        first = sup_mod._merge_defer_run_first

        def day(stamp):
            return time.gmtime(stamp).tm_mday
        notes = [note('QUESTION_OPEN', 1), note('', 2, 'deferred'),
                 note('PR_UNVERIFIED', 5)]
        self.assertEqual(day(first(notes, 1)), 5)
        notes = [note('PR_UNVERIFIED', 1), note('', 2, 'deferred'),
                 note('QUESTION_OPEN', 5)]
        self.assertEqual(day(first(notes, 1)), 5)
        # Two answers that both age are one run, as before.
        notes = [note('PR_UNVERIFIED', 1), note('', 2, 'deferred'),
                 note('DIRECTIVE_CHANGED', 5)]
        self.assertEqual(day(first(notes, 1)), 2)


class PersonMerges(_Managed):
    _ticket_args = {'case': 'multi-repo', 'requested': 'semi-auto',
                    'logmode': 'semi-auto'}

    def test_a_simple_semi_auto_ticket_is_a_persons_merge(self):
        """The shared rule would merge it. No pull request is read."""
        with mock.patch.object(orchestration, 'read_pr_live') as read:
            self._reap()
        read.assert_not_called()
        self.assertEqual(self._merges(), [])
        self.assertIn('|META|pr-auto-merge|skip|PERSON_MERGES: ',
                      self._log())
        self.assertEqual(self.sup._merge_deferred, {})
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))


class SharedRule(_Managed):

    def test_after_a_long_fault_one_try_comes_before_the_age(self):
        """A fleetd that was not ready for weeks could not note it. The
        pull request is fine by now: no person is needed."""
        self.facts.verified.clear()
        self._reap()
        QuestionOpen._back_date(self, 30)
        self._start()
        self.facts.verified.add(('acme/web', 12))
        self._pass(time.time())
        self.assertEqual(self._merges(), [MERGE])

    def test_ready_and_auto_the_shared_rule_decides(self):
        self._reap()
        self.assertEqual(self._merges(), [MERGE])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_t66_a_looser_epic_directive_is_not_merged(self):
        """Control's half of T66: whoever changed the directive, fleetd
        does not merge until a person has looked."""
        self.facts.directive_merge_pending = lambda tid: (
            'EPIC-1', 'one', 'sha')
        self._reap()
        self.assertEqual(self._merges(), [])
        self.assertIn('skip|DIRECTIVE_CHANGED: ', self._log())
        self.assertIn(TID, self.sup._merge_deferred)

    def test_unverified_ages_as_before(self):
        self.facts.verified.clear()
        self._reap()
        now = time.time()
        self._pass(now + 3600)
        self.assertIn(TID, self.sup._merge_deferred)
        self._pass(now + DAY + 60)
        self.assertNotIn(TID, self.sup._merge_deferred)
        self.assertIn('was never verified by fleetd in 24h', self._log())

    def test_the_two_waits_are_the_only_ones_that_do_not_age(self):
        self.assertEqual(sup_mod._enforce.MERGE_WAITS,
                         ('NOT_READY', 'QUESTION_OPEN'))
        self.assertLessEqual(set(sup_mod._enforce.MERGE_WAITS),
                             set(orchestration.MERGE_DEFER_CODES))


if __name__ == '__main__':
    unittest.main()
