"""fleetd's own merge in a managed deployment (control-enforcement, slice
E2a): it waits while fleetd is not ready or a question is open, and is made
when that is settled, however long it took and also after a restart.

The supervisor, the merge rule and the pipeline's scripts are real
(`test_auto_merge_supervisor._Base`); `gh` is a stub and the recorder a
stand-in that keeps fleetd's lines, as the ledger does.
"""

import contextlib
import io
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
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import test_auto_merge_supervisor as am  # noqa: E402

TID = am.TID
DAY = 86400
# merge-at-reviewed-commit: bound to the reviewed commit, never --auto.
MERGE = ('pr merge 12 --repo acme/web --squash --match-head-commit '
         + '%040d' % 12)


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
    _ticket_args = {'case': 'one-repo'}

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
        # The step after the merge is not what these tests are about.
        self.sup._judged_locked = lambda *a, **kw: None

    def _merges(self):
        return self._gh_calls('pr merge')

    def _resume(self):
        am.OffLockTest._resume(self)

    def _pass(self, now):
        self.sup._merge_deferred_pass(now=now)

    def _queue(self):
        return [e['reason'] for e in
                sup_mod._read_queue_entries(self.state_dir)]

    def _observed(self, at, state='merged', number=12):
        """A merge the merge poll observed, in control's own file."""
        path = Path(sup_mod._control_state.path('merge-observations',
                                                self.state_dir))
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, 'a') as fh:
            fh.write(json.dumps({
                'kind': 'merge', 'tid': TID, 'repo': 'acme/web',
                'pr': number, 'state': state, 'observed_at': at}) + '\n')

    @contextlib.contextmanager
    def _full_disk(self, when=lambda record: True):
        """No post-dispatch record for which `when` holds can be written.
        Yields what was said on stderr."""
        real, replace = post_dispatch._write, os.replace

        def write(state_dir, tid, record, *args, **kwargs):
            broken = (OSError(28, 'No space left on device')
                      if when(record) else replace)
            with mock.patch.object(post_dispatch.os, 'replace',
                                   side_effect=broken):
                return real(state_dir, tid, record, *args, **kwargs)
        with mock.patch.object(post_dispatch, '_write', write), \
                contextlib.redirect_stderr(io.StringIO()) as said:
            yield said


class AfterTheCall(_Managed):
    """E2d: GitHub can take the call and merge later, so fleetd looks."""

    def _lines(self):
        return [line.split('|', 1)[1] for line in self._log().splitlines()
                if '|observed: merged by' in line]

    def test_merged_at_once_is_recorded(self):
        real = orchestration.read_pr_live
        for state, lines in (
                ('MERGED', ['META|auto-merge|info|observed: merged by '
                            'fleetd acme/web#12']), ('OPEN', []), ('', [])):
            with self.subTest(state=state):
                self.setUp()

                def read(*args):
                    live = real(*args)
                    return ({**live, 'state': state, 'merged_at':
                             '2099-01-01T00:00:00Z'} if self._merges()
                            else live)
                with mock.patch.object(orchestration,
                                       'read_pr_live', read):
                    self._reap()
                self.assertEqual(self._merges(), [MERGE])
                self.assertEqual(self._lines(), lines)

    def test_merged_by_someone_else_names_the_pull_request(self):
        live = json.loads(self.pr_json.read_text())
        self.pr_json.write_text(json.dumps(
            {**live, 'state': 'MERGED', 'mergedAt': '2099-01-01T00:00:00Z'}))
        self._reap()
        self.assertEqual(self._merges(), [])
        self.assertEqual(self._lines(), [
            'META|auto-merge|info|observed: merged by worker acme/web#12'])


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

    def test_one_notice_a_day_for_a_record_and_a_deferral_of_it(self):
        """The deferral is made from the note of the same answer, and its
        time differs."""
        self._refused()
        record = post_dispatch.open_for(self.state_dir, TID)
        now = time.time()
        record['merge_waits'] = time.strftime(
            '%Y-%m-%dT%H:%M:%SZ', time.gmtime(now - 7200))
        post_dispatch._write(self.state_dir, TID, record)
        for hour in range(0, 73):
            self._pass(now + hour * 3600)
        self.assertIn(TID, self.sup._merge_deferred)
        self.assertEqual(len(self.posted), 3)

    def test_told_also_while_fleetd_is_ready(self):
        """S1 of the code review: the ledger is locked or its disk is full,
        which is no fault, so the self-check passes."""
        self.facts.settled = False
        self._reap()
        self.assertTrue(self.sup._enforce_ready().ok)
        now = time.time()
        for hour in range(0, 73):
            self._pass(now + hour * 3600)
        self.assertEqual(len(self.posted), 3)
        self.assertIn('decision ledger', self.posted[0])
        self.assertNotIn('self-check', self.posted[0])

    def test_no_notice_for_a_merge_nobody_waits_for(self):
        self._refused()
        now = time.time() + DAY
        for reason in ('_record_stale_reason', '_merge_wait_over'):
            self._start()
            self._pass(now - DAY)
            with mock.patch.object(self.sup, reason, return_value='gone'):
                self._pass(now)
        self.assertEqual(self.posted, [])
        record = post_dispatch.open_for(self.state_dir, TID)
        for item in record['items']:          # merged, another item is left
            item['done'] = item['kind'] == 'auto_merge'
        post_dispatch._write(self.state_dir, TID, record)
        self.assertEqual(post_dispatch.waiting_merges(self.state_dir), [])

    def test_a_mark_that_was_not_written_is_written_later(self):
        """S2: without the mark the record is too old after a week and the
        merge is dropped."""
        with self._full_disk(lambda r: r.get('merge_waits')) as said:
            self._refused()
            # The ledger's disk is full as well: no note of the answer.
            self.facts.lines[TID] = [
                note for note in self.facts.lines[TID]
                if note['kind'] != sup_mod._control_lines.MERGE_ATTEMPT]
            for _ in range(5):
                self.sup._spawn_hold_pass()
            now = time.time()
            self._pass(now)
            self._pass(now + DAY + 60)
            self.assertEqual(len(self.posted), 1)      # told all the same
            # Not run with a record that is too old by now.
            self.check.passed = True
            with mock.patch.object(self.sup, '_dispatch_phase_locked') as go:
                self.sup._consume_queue()
            go.assert_not_called()
        self.assertEqual(said.getvalue().count('cannot write'), 1)
        [since] = self.sup._merge_mark_pending.values()
        self.sup._spawn_hold_pass()
        self.assertEqual(self.sup._merge_mark_pending, {})
        self.assertEqual(post_dispatch.waiting_merges(self.state_dir),
                         [(TID, since)])
        self._resume()
        self.assertEqual(self._merges(), [MERGE])

    def test_a_few_notices_a_pass_and_none_is_lost(self):
        """N3: each can take the main thread half a minute."""
        now = time.time()
        tids = [f'T-{n}' for n in range(1, 6)]
        sent, tries = [], []

        def notify(tid, text):
            tries.append(tid)
            if tid == 'T-1':
                return False                  # always times out
            sent.append(tid)
        self.sup._notify_control = notify
        with mock.patch.object(post_dispatch, 'waiting_merges',
                               return_value=[(t, now) for t in tids]), \
                mock.patch.object(post_dispatch, 'open_for',
                                  return_value={'log_file': ''}), \
                mock.patch.object(self.sup, '_record_stale_reason',
                                  return_value=''):
            self._pass(now)
            for n in range(1, 4):
                self._pass(now + DAY + n)
                self.assertEqual(len(tries), n * 2)
        self.assertEqual(sorted(sent), tids[1:])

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
    test_told_also_while_fleetd_is_ready = None
    test_a_mark_that_was_not_written_is_written_later = None


class RecordNotWritten(_Managed):
    """S3: the disk is full when the review is reaped."""

    def _cycle(self):
        """The next reap pass."""
        skip = router_step.Inspector(True, 'skip', '', '')
        no_retro = router_step.RetroCheck(False, (), False, True, '')
        with mock.patch.object(router_step, 'inspector',
                               return_value=skip), \
                mock.patch.object(router_step, 'retro_check',
                                  return_value=no_retro), \
                mock.patch.object(self.sup, 'spawn_phase') as spawn, \
                mock.patch.object(orchestration, 'finalize_terminal',
                                  return_value=[]):
            with self.sup._state_lock:
                self.sup._reap_children_locked()
            self.sup._drain_offlock()
        return [c.args[1] for c in spawn.call_args_list]

    def test_the_reap_waits_and_the_merge_is_made(self):
        with self._full_disk() as said:
            spawned, _ = self._reap()
            self.assertEqual(spawned, [])
            for _ in range(5):
                self.assertEqual(self._cycle(), [])
                self.sup._spawn_hold_pass()
            # Something else queues the ticket: the review must not run
            # again.
            sup_mod._queue_append_entry(self.state_dir, {
                'tid': TID, 'reason': 'click'})
            with mock.patch.object(self.sup, '_dispatch_phase_locked') as go:
                self.sup._consume_queue()
            go.assert_not_called()
        self.assertLessEqual(said.getvalue().count('cannot'), 2)
        self.assertEqual(self._merges(), [])
        self.assertEqual(self.sup._spawn_holds._rows[TID]['code'],
                         'STEP_NOT_STORED')
        self.assertIn('in memory', self.sup._version_exit_blocker())
        lines = self._log().count('|PR-REVIEW|')
        self.assertTrue(self._cycle())
        self.assertEqual(self._merges(), [MERGE])
        self.assertEqual(self.sup._reap_pending, {})
        # What the reap did before that point was not done twice.
        self.assertEqual(self._log().count('|PR-REVIEW|'), lines)
        self.sup._spawn_hold_pass()
        self.assertEqual(self.sup._spawn_holds._rows, {})

    def test_a_paused_ticket_runs_nothing(self):
        """R2 of the re-check: as at an ordinary reap."""
        for name in ('_control_held_locked', '_log_hold_reason_locked'):
            with self.subTest(hold=name):
                self.setUp()
                with self._full_disk():
                    self._reap()
                with mock.patch.object(self.sup, name,
                                       return_value='PAUSED'):
                    self.assertEqual(self._cycle(), [])
                    self.assertEqual(self._cycle(), [])
                self.assertEqual(self._merges(), [])
                self.assertIsNone(
                    post_dispatch.open_for(self.state_dir, TID))
                self.assertIn(TID, self.sup._reap_pending)
                self.assertTrue(self._cycle())
                self.assertEqual(self._merges(), [MERGE])
                self.assertEqual(self.sup._reap_pending, {})

    def _failing(self, name, when='before', cycles=4):
        """`cycles` reap passes with room on the disk while the method
        `name` raises before or after it did its work. Returns how often it
        was called."""
        with self._full_disk():
            self._reap()
        real, calls = getattr(self.sup, name), []

        def fails(*args, **kwargs):
            calls.append(1)
            if when == 'after':
                real(*args, **kwargs)
            raise RuntimeError('x')
        with mock.patch.object(self.sup, name, fails), \
                contextlib.redirect_stderr(io.StringIO()) as said:
            for _ in range(cycles):
                self.assertEqual(self._cycle(), [])
        self.assertEqual(said.getvalue().count('not finished'), 1)
        return len(calls)

    def test_an_error_before_anything_ran_is_tried_again(self):
        """R3: the entry is not lost."""
        self.assertEqual(self._failing('_begin_post_dispatch_locked'), 4)
        self.assertIn(TID, self.sup._reap_pending)
        self.assertTrue(self._cycle())
        self.assertEqual(self._merges(), [MERGE])
        self.assertEqual(self.sup._reap_pending, {})

    def test_an_error_after_a_part_ran_repeats_none(self):
        """The queue pass goes on with the open record."""
        for name, when in (('_begin_post_dispatch_locked', 'after'),
                           ('_park_offlock_locked', 'before')):
            with self.subTest(name=name):
                self.setUp()
                self.assertEqual(self._failing(name, when), 1)
                self.assertEqual((self.sup._reap_pending, self._queue()),
                                 ({}, ['reap-resume']))
                self._resume()
                self.assertEqual(self._merges(), [MERGE])

    def test_it_goes_on_at_the_step_the_last_item_chose(self):
        """The feedback check can send the ticket back."""
        def finish(tid, table, decision, counters):
            return decision._replace(step_id='PR_ITERATE')
        with mock.patch.object(self.sup, '_park_offlock_locked',
                               return_value=False), \
                mock.patch.object(self.sup, '_finish_post_dispatch_locked',
                                  finish):
            self._failing('_act_on_next_step_locked')
        self.assertEqual(sup_mod._store_get_position(
            str(self.state_dir), TID)['position'], 'PR_ITERATE')

    def test_a_ticket_that_was_to_stop_does_not_go_on(self):
        stop = sup_mod._phase_mod._terminal(1, 'X', 'stop')
        with mock.patch.object(sup_mod.Supervisor,
                               '_begin_post_dispatch_locked',
                               side_effect=['unwritten'] + [stop] * 9):
            self._reap()
            with mock.patch.object(
                    self.sup, '_act_on_next_step_locked',
                    side_effect=RuntimeError('x')) as act:
                for _ in range(4):
                    self._cycle()
        act.assert_called_once()
        self.assertEqual(self._queue(), [])
        self.assertIn(TID, self.sup._reap_pending)
        self.sup._spawn_hold_pass()
        self.assertEqual(self.sup._spawn_holds._rows[TID]['code'],
                         'STEP_NOT_STORED')
        with mock.patch.object(self.sup, '_fenced_generation',
                               return_value=1):     # a person's restart
            self._cycle()
        self.assertEqual(self.sup._reap_pending, {})

    def test_a_ticket_that_was_restarted_or_stopped_does_not_go_on(self):
        for name, value in (('_fenced_generation', 1),
                            ('_facts_wait_stale_locked', 'stopped')):
            with self._full_disk():
                self._reap()
            self.assertIn(TID, self.sup._reap_pending)
            with mock.patch.object(self.sup, name, return_value=value):
                self.assertEqual(self._cycle(), [])
            self.assertEqual((self._merges(), self.sup._reap_pending),
                             ([], {}))
            self.assertNotIn('stale record', self._log())   # none opened

    def test_not_managed_it_goes_on_as_before(self):
        self.sup._deployment = m.TWO_USER
        with self._full_disk():
            spawned, _ = self._reap()
        self.assertTrue(spawned)
        self.assertEqual(self.sup._reap_pending, {})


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

    def test_the_notice_says_what_a_person_must_do(self):
        """N1 and N2."""
        now = time.time() + 3600
        self._pass(now)
        self._pass(now + DAY + 60)
        self.facts.question = 'unknown'
        self._pass(now + 2 * DAY + 60)
        some, unknown = self.posted
        self.assertIn('A person must answer it', some)
        self.assertIn('its notes cannot be read', unknown)
        self.assertNotIn('answer', unknown)
        for text in self.posted:
            self.assertIn('any other to a person', text)
            self.assertNotIn('Nothing else', text)

    def _merged_by_a_person(self, waits=False):
        """One more pass. No pull request is read and nobody is told."""
        calls = len(self._gh_calls())
        self._pass(time.time() + 3600)
        self._pass(time.time() + DAY + 3660)
        self.assertEqual(len(self._gh_calls()), calls)
        self.assertEqual(TID in self.sup._merge_deferred, waits)
        self.assertEqual(len(self.posted), int(waits))

    def test_merged_by_a_person_instead_of_an_answer(self):
        """S5: the merge poll observed it."""
        self._observed('2026-12-01T00:00:00Z')
        self._merged_by_a_person()

    def test_another_merge_does_not_count(self):
        self._observed('2025-12-01T00:00:00Z')             # an earlier run
        self._observed('2026-12-01T00:00:00Z', number=11)
        self._observed('2026-12-01T00:00:00Z', state='closed')
        self._merged_by_a_person(waits=True)

    def _done(self):
        """The manifest as Step 6a of the review leaves it."""
        root = self.tickets / '.ticket-auto' / 'initiatives'
        path = root / 'INIT-1' / 'tickets' / TID / 'planner' / 'manifest.json'
        path.parent.mkdir(parents=True)
        (root / '_index').mkdir()
        (root / '_index' / f'{TID}.initiative').write_text('INIT-1\n')
        path.write_text(json.dumps({'ticket_id': TID, 'stage': 'Done',
                                    'flags': ['reviewed']}))
        self.assertEqual(sup_mod._gate_hold_mod._read_ticket_manifest(
            TID, repos_root=str(self.tickets)).get('stage'), 'Done')

    def test_a_ticket_at_done(self):
        """R1 of the re-check: Done is no merge. The review worker writes
        it and its merge can still fail. Told, and merged when answered."""
        self._done()
        now = time.time()
        for hour in range(1, 97):
            self._pass(now + hour * 3600)
        self.assertEqual(len(self.posted), 4)
        self.assertEqual(self._merges(), [])
        self.facts.question = 'none'
        for hour in range(97, 120):
            self._pass(now + hour * 3600)
        self.assertEqual(self._merges(), [MERGE])
        self.assertEqual(len(self.posted), 4)

    def test_the_merge_poll_sees_the_merge_of_a_ticket_at_done(self):
        """The real sweep: it asks for no stage."""
        self._done()
        (self.state_dir / 'runs.jsonl').write_text(json.dumps({
            'kind': 'run', 'tid': TID, 'pr': {'repo': 'acme/web', 'pr': 12},
            'ended_at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())
        }) + '\n')
        self.pr_json.write_text(json.dumps({
            'state': 'MERGED', 'mergedAt': '2026-12-10T00:00:00Z',
            'mergeCommit': {'oid': 'abc'}, 'baseRefName': 'main',
            'mergedBy': {'login': 'a-person'}}))
        with mock.patch.dict(os.environ, {
                sup_mod.CONTROL_FACTS_DIR_SETTING: str(self.root / 'facts')}):
            self.sup._merge_poll_sweep()
        [seen] = self.sup._merge_poll_observations()
        self.assertEqual((seen['state'], seen['pr']), ('merged', 12))
        self._merged_by_a_person()

    def test_not_managed_nothing_more_is_read(self):
        self.sup._deployment = m.TWO_USER
        with mock.patch.object(self.sup, '_merge_poll_observations') as read:
            self.assertEqual(self.sup._merge_deferred_stale(
                TID, self.sup._merge_deferred[TID]), '')
        read.assert_not_called()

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
    _ticket_args = {'case': 'one-repo', 'requested': 'semi-auto',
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
