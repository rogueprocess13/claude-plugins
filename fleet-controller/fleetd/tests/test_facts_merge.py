"""The merge rule and the merge observation under control facts
(control-recorded-facts, slice 5; design D9 and D12).

fleetd's own entry points with a real `facts.Recorder`: the merge
(`orchestration.run_auto_merge`), the feedback check
(`orchestration.run_pr_feedback_check`) and the merge-poll sweep's control
set (`Supervisor._merge_poll_control_env`). The bash entry points and both
parity tables are in `ticket-auto-pipeline/lib/tests/test-pr-merge-gate.sh`,
`test-pr-feedback-check.sh` and `test-merge-poll.sh`; fleetd's half of the
tables is in `test_orchestration.py` and `test_auto_merge_supervisor.py`.

Catalogue ids (design "New tests for the catalogue"): F4 (revision 9
outcomes, the merge part), F17, F17b, F17c (no merge call), F17d (the sweep
set). The pause of F4/F17c is slice 4c's.

No network: fleetd's pull-request read is a stub (`pr_read`), and the
merge's own `gh` calls go to a fake `orchestration._gh`.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_facts_merge.py -v
"""

import json
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts as f  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests.test_facts import TID, _line  # noqa: E402
from fleetd.tests.test_facts_prs import (  # noqa: E402
    _ctx, _GitHub, _head, _pr, _PrEnv)

REPO_ROOT = Path(__file__).resolve().parents[3]
TICKET_AUTO_LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
BRANCH = 'feat/TST-7-x'
PAIR = ('o/app', 12)


def _review(number=12):
    """The PR review of one ticket, passed, for pull request `number`."""
    return [
        _line('PR-REVIEW|pr-review|waiting|Agent launched'),
        _line(f'PR-REVIEW|checkout-pr|done|{number}'),
        _line('META|phase-route-anchor|info|PR-REVIEW attempt=1'),
        _line('META|phase-result|info|' + json.dumps(
            {'phase': 'PR-REVIEW', 'claimed_verdict': 'PASS',
             'parse_status': 'ok'}, separators=(',', ':'))),
        _line('PR-REVIEW|pr-review|done|OK — Verdict: fine'),
    ]


class _Gh:
    """The merge's own `gh` calls (`orchestration._gh`): `pr view` answers
    `view`, `pr merge` succeeds."""

    def __init__(self, head=BRANCH, state='OPEN'):
        self.view = {'headRefName': head, 'state': state}
        self.calls = []

    def __call__(self, args, timeout, env=None):
        self.calls.append(list(args))
        if args[:2] == ['pr', 'view']:
            return json.dumps(self.view)
        return ''

    def merges(self):
        return [c for c in self.calls if c[:2] == ['pr', 'merge']]

    def views(self):
        return [c for c in self.calls if c[:2] == ['pr', 'view']]


class _Base(unittest.TestCase):

    def setUp(self):
        self.env = _PrEnv(self, gh=_GitHub())
        self.rec = self.env.recorder(read=False)
        self.head = [_line('META|autonomy|info|auto'), _ctx(BRANCH),
                     _line('META|outcome-label|info|Smooth')]
        self.log_path = self.env.root / f'{TID}-pipeline.log'

    def ticket(self, extra=(), bracket_prs=True):
        """A ticket at STEP_4_5's reap: the pull request is seen, not read
        (the recorder has no reader yet). `bracket_prs` False: the
        `pr-created` line lies outside the bracket (a person's run, F17)."""
        prs = [_pr(12)]
        log = self.head + prs + list(extra)
        self.rec.first_dispatch(TID, 1, self.env.obs(log[:2], whole=True))
        self.rec.drain_once()
        bracket = log if bracket_prs else self.head
        self.rec.reaped(TID, 'STEP_4_5', 4,
                        self.env.obs(log, step='STEP_4_5', bracket=bracket))
        self.rec.drain_once()
        facts = self.rec.facts_of(TID)
        self.assertIn(PAIR, facts['prs_seen'])
        self.assertNotIn(PAIR, facts['prs_verified'])
        self.rec._pr_read = self.env.gh
        self.log_path.write_text('\n'.join(log + _review()) + '\n')

    def merge(self, gh=None):
        gh = gh or _Gh()
        with mock.patch.object(orchestration, '_gh', gh):
            result = orchestration.run_auto_merge(
                {'kind': 'auto_merge'},
                {'tid': TID, 'LOG_FILE': str(self.log_path),
                 'autonomy': 'auto', 'complexity': 'simple',
                 'integration_branch': '', 'merge_policy': '',
                 'control_facts': self.rec},
                lib_dir=TICKET_AUTO_LIB)
        return result, gh

    def text(self):
        return self.log_path.read_text()


# ── the merge (D9) ──────────────────────────────────────────────────────────

class MergeVerifiesFirst(_Base):
    """F4 (revision 9) and F17/F17b at fleetd's merge."""

    def test_f4_a_matching_read_verifies_and_the_merge_goes_on(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.OK, self.text())
        self.assertEqual(len(gh.merges()), 1)
        # fleetd's read was the live read: no second `gh pr view`.
        self.assertEqual(gh.views(), [])
        self.assertEqual(self.env.gh.calls, [PAIR])
        self.assertIn(PAIR, self.rec.facts_of(TID)['prs_verified'])
        self.rec.drain_once()
        verified = [n for n in self.env.notes_of()
                    if n['fact'] == f.FACT_PRS
                    and n['source'] == f.SOURCE_VERIFIED]
        self.assertEqual(len(verified), 1)

    def test_f4_f17b_a_failed_read_skips_with_no_merge_and_no_hold(self):
        self.ticket()
        self.env.gh.answers[PAIR] = None
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertEqual(gh.calls, [])
        self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: PR 12 ',
                      self.text())
        self.assertEqual(self.env.notices, [])
        # Backing off: the next attempt reads nothing.
        self.merge()
        self.assertEqual(self.env.gh.calls, [PAIR])
        # F17b: once the back-off ended and gh works, the pair joins.
        self.env.clock.now += f.PR_BACKOFF_FIRST + 1
        self.env.gh.answers[PAIR] = _head(BRANCH)
        result, gh = self.merge()
        self.assertEqual(len(gh.merges()), 1, self.text())

    def test_f4_f17c_another_head_is_unknown_and_never_merged(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head('feat/other')
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertEqual(gh.calls, [])
        self.assertIn('|META|pr-auto-merge|skip|PR_UNKNOWN: PR 12 ',
                      self.text())
        self.assertEqual(self.rec.facts_of(TID)['pr_settled'][PAIR],
                         f.PR_UNKNOWN)
        # Settled for the epoch: never read again, never merged.
        self.merge()
        self.assertEqual(self.env.gh.calls, [PAIR])

    def test_f17_a_pull_request_from_outside_every_bracket_joins(self):
        self.ticket(bracket_prs=False)
        self.env.gh.answers[PAIR] = _head(BRANCH)
        result, gh = self.merge()
        self.assertEqual(len(gh.merges()), 1, self.text())
        self.assertIn(PAIR, self.rec.facts_of(TID)['prs_verified'])

    def test_verified_is_not_merged_nor_open(self):
        """Rule 1 of the 4a review: a verified pair is read live again
        before the merge; a closed one is never merged."""
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        self.rec._verify_for_use(TID, 'o/app', 12, 5, False)
        self.assertIn(PAIR, self.rec.facts_of(TID)['prs_verified'])
        result, gh = self.merge(_Gh(state='CLOSED'))
        self.assertEqual(len(gh.views()), 1)
        self.assertEqual(gh.merges(), [])
        self.assertIn('|META|pr-auto-merge|skip|PR_CLOSED: ', self.text())

    def test_the_live_head_is_compared_with_the_control_branch_record(self):
        """Rule 2: the branch the head must equal is the epoch's first
        branch record, not the last `META|branch-context` line."""
        forged = _ctx('feat/someone-else')
        self.ticket(extra=[forged])
        self.env.gh.answers[PAIR] = _head(BRANCH)
        result, gh = self.merge()
        self.assertEqual(len(gh.merges()), 1, self.text())
        # A live head that is the forged line's branch is a mismatch.
        self.setUp()
        self.ticket(extra=[forged])
        self.env.gh.answers[PAIR] = _head(BRANCH)
        self.rec._verify_for_use(TID, 'o/app', 12, 5, False)
        result, gh = self.merge(_Gh(head='feat/someone-else'))
        self.assertEqual(gh.merges(), [])
        self.assertIn('|META|pr-auto-merge|skip|PR_HEAD_MISMATCH: ',
                      self.text())

    def test_before_the_first_ledger_read_the_merge_waits(self):
        self.log_path.write_text('\n'.join(self.head + [_pr(12)]
                                           + _review()) + '\n')
        rec = self.env.recorder()   # never drained: not read
        self.rec = rec
        result, gh = self.merge()
        self.assertEqual(gh.calls, [])
        self.assertEqual(self.env.gh.calls, [])
        self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: ',
                      self.text())

    def test_the_hourly_budget_holds_at_the_merge(self):
        self.ticket()
        self.env.gh.answers[PAIR] = None
        window = self.rec._read_times.setdefault(TID, __import__(
            'collections').deque())
        window.extend([self.env.clock.now] * f.PR_READS_PER_HOUR)
        result, gh = self.merge()
        self.assertEqual(self.env.gh.calls, [])
        self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: ',
                      self.text())


# ── the feedback check (D9) ─────────────────────────────────────────────────

class FeedbackCheck(_Base):

    def _check(self):
        calls = []

        def _script(*args, **kwargs):
            calls.append(args)
            return orchestration._router_step.PrFeedback(True, 'STEP_6', '')
        ctx = {'tid': TID, 'LOG_FILE': str(self.log_path),
               'control_facts': self.rec}
        with mock.patch.object(orchestration._router_step,
                               'pr_feedback_check', side_effect=_script):
            result = orchestration.run_pr_feedback_check(
                {'kind': 'pr_feedback_check'}, ctx, lib_dir=TICKET_AUTO_LIB)
        return result, calls

    def test_an_unverified_pull_request_is_never_step_6(self):
        self.ticket()
        self.env.gh.answers[PAIR] = None
        result, calls = self._check()
        self.assertEqual((result.status, result.detail),
                         (orchestration.OK, 'STEP_5'))
        self.assertEqual(calls, [])
        self.assertIn('|META|pr-feedback-check|warn|PR_UNVERIFIED: PR 12 ',
                      self.text())

    def test_a_verified_pull_request_is_checked_as_before(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        result, calls = self._check()
        self.assertEqual(result.detail, 'STEP_6')
        self.assertEqual(len(calls), 1)

    def test_the_script_s_unavailable_answer_falls_back(self):
        """A race: fleetd verified, the script's facts file did not list it
        yet. `NEXT=UNAVAILABLE` is never a route."""
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        ctx = {'tid': TID, 'LOG_FILE': str(self.log_path),
               'control_facts': self.rec}
        answer = orchestration._router_step.PrFeedback(
            False, '', 'PR_UNVERIFIED: not verified')
        with mock.patch.object(orchestration._router_step,
                               'pr_feedback_check', return_value=answer):
            result = orchestration.run_pr_feedback_check(
                {'kind': 'pr_feedback_check'}, ctx, lib_dir=TICKET_AUTO_LIB)
        self.assertEqual((result.status, result.detail),
                         (orchestration.OK, 'STEP_5'))


# ── the merge-poll sweep's control set (D12) ────────────────────────────────

class MergePollSet(_Base):

    def _sup(self):
        state = self.env.root / 'state'
        state.mkdir(exist_ok=True)
        return types.SimpleNamespace(
            _facts=self.rec, _state_dir=state,
            MERGE_POLL_VERIFY_READS=sup_mod.Supervisor.MERGE_POLL_VERIFY_READS,
            MERGE_POLL_VERIFY_TIMEOUT=(
                sup_mod.Supervisor.MERGE_POLL_VERIFY_TIMEOUT),
            MERGE_POLL_CONTROL_LIMIT=sup_mod.Supervisor.MERGE_POLL_CONTROL_LIMIT)

    def _runs(self, state, *events):
        runs = state / 'runs.jsonl'
        runs.write_text(''.join(json.dumps(e) + '\n' for e in events))
        return runs

    def _env(self, sup, runs):
        return sup_mod.Supervisor._merge_poll_control_env(sup, runs)

    RUN = {'kind': 'run', 'tid': TID, 'pr': {'pr': 12, 'repo': 'o/app'}}

    def test_f17d_a_verified_candidate_is_in_the_set(self):
        self.ticket(bracket_prs=False)
        self.env.gh.answers[PAIR] = _head(BRANCH)
        self.rec._verify_for_use(TID, 'o/app', 12, 5, False)
        sup = self._sup()
        env = self._env(sup, self._runs(sup._state_dir, self.RUN))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], f'{TID}:o/app:12')
        self.assertTrue(env['MERGE_POLL_CONTROL_FILE'].endswith(
            'merge-observations.jsonl'))

    def test_an_ended_ticket_s_candidate_is_read_and_no_file_written(self):
        self.ticket()
        with self.rec._lock:
            self.rec._active.discard(TID)
        facts_file = self.env.facts_dir / f'{TID}.facts'
        if facts_file.exists():
            facts_file.unlink()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        sup = self._sup()
        env = self._env(sup, self._runs(sup._state_dir, self.RUN))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], f'{TID}:o/app:12')
        self.assertEqual(self.env.gh.calls, [PAIR])
        self.assertFalse(facts_file.exists())

    def test_f17c_an_unknown_head_is_left_out(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head('feat/other')
        sup = self._sup()
        with mock.patch('sys.stderr'):
            env = self._env(sup, self._runs(sup._state_dir, self.RUN))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], '')

    def test_a_forged_merged_record_ends_the_candidate_closes_nothing(self):
        """A merged kind:"merge" record in runs.jsonl ends the candidate;
        only the control file's merged observations stay in the set."""
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        sup = self._sup()
        forged = {'kind': 'merge', 'tid': TID, 'pr': 12, 'repo': 'o/app',
                  'state': 'merged', 'observed_at': '2099-01-01T00:00:00Z'}
        env = self._env(sup, self._runs(sup._state_dir, self.RUN, forged))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], '')
        self.assertEqual(self.env.gh.calls, [])

    def test_before_the_first_ledger_read_the_set_is_empty(self):
        self.rec = self.env.recorder()
        sup = self._sup()
        env = self._env(sup, self._runs(sup._state_dir, self.RUN))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], '')


if __name__ == '__main__':
    unittest.main()
