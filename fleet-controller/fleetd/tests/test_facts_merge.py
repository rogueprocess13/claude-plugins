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
    OID, _ctx, _GitHub, _head, _pr, _PrEnv)

REPO_ROOT = Path(__file__).resolve().parents[3]
TICKET_AUTO_LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
BRANCH = 'feat/TST-7-x'
PAIR = ('o/app', 12)


def _review(number=12, commit=OID, base='develop'):
    """The PR review of one ticket, passed, for pull request `number`; it
    recorded `commit` on `base` (merge-at-reviewed-commit)."""
    return [
        _line('PR-REVIEW|pr-review|waiting|Agent launched'),
        _line('PR-REVIEW|find-pr|start|Finding PR'),
        _line(f'META|pr-reviewed|info|o/app#{number} {commit} {base}'),
        _line(f'PR-REVIEW|checkout-pr|done|{number}'),
        _line('META|phase-route-anchor|info|PR-REVIEW attempt=1'),
        _line('META|phase-result|info|' + json.dumps(
            {'phase': 'PR-REVIEW', 'claimed_verdict': 'PASS',
             'parse_status': 'ok'}, separators=(',', ':'))),
        _line('PR-REVIEW|pr-review|done|OK — Verdict: fine'),
    ]


class _Gh:
    """The merge's own `gh` calls (`orchestration._gh`): `pr view` answers
    the fields of `view` it asks for, `pr merge` succeeds."""

    def __init__(self, head=BRANCH, state='OPEN', base='develop',
                 cross=False, merged_at=None, oid=OID):
        self.view = {'headRefName': head, 'state': state,
                     'baseRefName': base, 'isCrossRepository': cross,
                     'headRefOid': oid}
        if merged_at is not None:
            self.view['mergedAt'] = merged_at
        self.calls = []

    def __call__(self, args, timeout, env=None):
        self.calls.append(list(args))
        if args[:2] == ['pr', 'view'] and '--jq' in args:
            # The fresh read of head and base right before the merge.
            return f"{self.view['headRefOid']} {self.view['baseRefName']}"
        if args[:2] == ['pr', 'view']:
            fields = args[args.index('--json') + 1].split(',')
            return json.dumps({k: v for k, v in self.view.items()
                               if k in fields})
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
        self.reviewed()

    def reviewed(self, records=(('o/app', 12, OID, 'develop'),), gen=5):
        """The review's reap stores its record as an `unread` fact
        (merge-at-reviewed-commit, design E); with no read planned, the
        merge's own live read fills it in."""
        reader, self.rec._pr_read = self.rec._pr_read, None
        try:
            self.rec._plan_reviewed(TID, gen, 'STEP_4_6',
                                    [list(r) for r in records])
        finally:
            self.rec._pr_read = reader

    def merge(self, gh=None):
        gh = gh or _Gh()
        with mock.patch.object(orchestration, '_gh', gh), \
                mock.patch.object(orchestration, 'epic_checks',
                                  lambda *_a, **_kw: ('', '')):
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

    def test_a_record_rewritten_after_the_review_is_not_merged(self):
        # Security review (merge-at-reviewed-commit, design E): a worker
        # that rewrites the log's record after the review's reap, to the
        # commit it pushed since, does not make that commit the fact.
        other = 'a' * 40
        self.ticket()
        self.log_path.write_text('\n'.join(
            self.head + [_pr(12)] + _review(commit=other)) + '\n')
        self.env.gh.answers[PAIR] = _head(BRANCH, oid=other)
        result, gh = self.merge(_Gh(oid=other))
        self.assertEqual(gh.merges(), [])
        self.assertIn('|META|pr-auto-merge|skip|REVIEWED_HEAD_MOVED: ',
                      self.text())
        self.assertEqual(self.rec.facts_of(TID)['reviewed'][('o/app', 12)],
                         {'repo': 'o/app', 'commit': OID, 'base': 'develop',
                          'state': f.REVIEWED_UNREAD, 'review': 5})

    def test_f4_a_matching_read_verifies_and_the_merge_goes_on(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.OK, self.text())
        self.assertEqual(len(gh.merges()), 1)
        # fleetd's read was the live read: no second full `gh pr view`,
        # only the head and base read right before the merge
        # (merge-at-reviewed-commit).
        self.assertEqual([v for v in gh.views() if '--jq' not in v], [])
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



class ControlLiveRead(_Base):
    """Slice 5 review: the live read before the merge checks the base and
    the repository (S1) and the merge time (S2); a dropped read is not a
    verdict (S8); a leading zero is refused (B-N2); a verify read of a
    merged or closed pull request, and a timed-out one (B-N5)."""

    def _verified(self, extra=()):
        self.ticket(extra=extra)
        self.env.gh.answers[PAIR] = _head(BRANCH)
        self.rec._verify_for_use(TID, 'o/app', 12, 5, False)
        self.assertIn(PAIR, self.rec.facts_of(TID)['prs_verified'])

    def test_s1_the_live_read_asks_base_repository_and_merge_time(self):
        self._verified()
        result, gh = self.merge()
        self.assertEqual(len(gh.merges()), 1, self.text())
        self.assertEqual(gh.views()[0][-1],
                         'headRefName,state,baseRefName,headRefOid,'
                         'isCrossRepository,'
                         'mergedAt')

    def test_s1_a_retargeted_pull_request_is_not_merged(self):
        self._verified()
        result, gh = self.merge(_Gh(base='main'))
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertEqual(gh.merges(), [])
        self.assertIn("|META|pr-auto-merge|skip|PR_BASE_MISMATCH: PR 12 "
                      "base 'main' ", self.text())
        result, gh = self.merge(_Gh(base=None))
        self.assertEqual(gh.merges(), [])
        self.assertIn("PR_BASE_MISMATCH: PR 12 base '(unread)'", self.text())

    def test_s1_another_repository_or_an_unread_one_is_not_merged(self):
        self._verified()
        for cross in (True, None):
            with self.subTest(cross=cross):
                result, gh = self.merge(_Gh(cross=cross))
                self.assertEqual(result.status, orchestration.SKIPPED)
                self.assertEqual(gh.merges(), [])
        self.assertEqual(self.text().count(
            '|META|pr-auto-merge|skip|PR_UNKNOWN: PR 12 is from another '
            'repository'), 2)

    def test_s2_merged_in_this_epoch_is_observed(self):
        self.ticket()   # the pair is a bracket pair: merged may verify
        since = self.rec.merge_facts(TID)['epoch_since']
        self.assertEqual(since, '1970-01-01T00:16:40Z')
        self.env.gh.answers[PAIR] = _head(BRANCH, state='MERGED')
        result, gh = self.merge(_Gh(state='MERGED',
                                    merged_at='2026-12-01T10:00:00Z'))
        self.assertEqual(result.status, orchestration.OK, self.text())
        self.assertEqual(gh.merges(), [])
        # fleetd's verify read carries no merge time: read again for it.
        self.assertEqual(len(gh.views()), 1)
        # Managed only, the line names the pull request too.
        self.assertIn('|META|auto-merge|info|observed: merged by worker\n',
                      self.text())

    def test_s2_merged_before_the_epoch_or_at_an_unknown_time_skips(self):
        self._verified()
        for merged_at, code in (('1970-01-01T00:00:01Z', 'PR_MERGED_EARLIER'),
                                (None, 'MERGE_INPUT_MISSING'),
                                ('yesterday', 'MERGE_INPUT_MISSING')):
            with self.subTest(merged_at=merged_at):
                result, gh = self.merge(_Gh(state='MERGED',
                                            merged_at=merged_at))
                self.assertEqual(result.status, orchestration.SKIPPED)
                self.assertIn(f'|META|pr-auto-merge|skip|{code}: ',
                              self.text())
        self.assertNotIn('observed: merged by worker', self.text())
        # No epoch start known: never "already merged" either.
        with mock.patch.object(self.rec, 'merge_facts', side_effect=lambda t:
                               dict(f.Recorder.merge_facts(self.rec, t),
                                    epoch_since='')):
            result, gh = self.merge(_Gh(state='MERGED',
                                        merged_at='2026-12-01T10:00:00Z'))
        self.assertEqual(result.status, orchestration.SKIPPED)

    def test_s2_epoch_since_is_rebuilt_from_the_ledger(self):
        self.ticket()
        self.rec.drain_once()
        first = min(r['ts'] for r in self.env.records()
                    if r['kind'] == 'note'
                    and (r.get('ext') or {}).get('ticket') == TID
                    and (r.get('ext') or {}).get('epoch') == 0)
        again = self.env.recorder()
        again.drain_once()
        self.assertEqual(again.merge_facts(TID)['epoch_since'], first)
        self.assertEqual(again.merge_facts('TST-999')['epoch_since'], '')

    def test_s8_a_result_dropped_during_the_read_is_not_a_verdict(self):
        self.ticket()

        def leaves(repo, number, timeout):
            self.rec._active.discard(TID)
            return _head(BRANCH)
        self.rec._pr_read = leaves
        code, found = self.rec.verify_for_use(TID, 'o/app', 12, timeout=5)
        self.assertEqual(code, f.PR_DROPPED)
        self.assertEqual(found['head'], BRANCH)
        self.assertNotIn(PAIR, self.rec.facts_of(TID)['prs_verified'])
        # An epoch roll during the read drops it too.
        self.rec._active.add(TID)

        def rolls(repo, number, timeout):
            with self.rec._lock:
                self.rec.index.tickets[TID] = (
                    self.rec.index.tickets[TID].next_epoch())
            return _head(BRANCH)
        self.rec._pr_read = rolls
        code, _found = self.rec.verify_for_use(TID, 'o/app', 12, timeout=5)
        self.assertEqual(code, f.PR_DROPPED)
        # The merge reads it as PR_UNVERIFIED (a deferral), never verified.
        stub = types.SimpleNamespace(
            verify_for_use=lambda *a, **k: (f.PR_DROPPED, _head(BRANCH)))
        inputs = orchestration.MergeInputs(
            tid=TID, log_file='', requested='', mode='', merge_policy='',
            integration_branch='', complexity='', complex_allowed=False,
            outcome='', review_terminal='', route_verdict='',
            route_source='', pr_raw='12', ticket_branch='', repo='o/app',
            live=None, sources={})
        self.assertEqual(orchestration.control_pr_check(stub, inputs),
                         (orchestration.PR_UNVERIFIED, None))

    def test_bn2_a_leading_zero_is_refused_on_the_control_path(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        self.log_path.write_text(self.text().replace(
            'checkout-pr|done|12', 'checkout-pr|done|012'))
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertEqual((gh.calls, self.env.gh.calls), ([], []))
        self.assertIn('|META|pr-auto-merge|skip|PR_NUMBER_INVALID: PR 012 ',
                      self.text())

    def test_bn5_a_verify_read_of_a_merged_or_closed_pull_request(self):
        # Merged, outside every bracket: maybe an earlier epoch's.
        self.ticket(bracket_prs=False)
        self.env.gh.answers[PAIR] = _head(BRANCH, state='MERGED')
        result, gh = self.merge()
        self.assertEqual((result.status, gh.calls),
                         (orchestration.SKIPPED, []))
        self.assertIn('|META|pr-auto-merge|skip|PR_NOT_OPEN: PR 12 ',
                      self.text())
        # Closed, in a bracket: the pair stays unsettled (a reopen may
        # verify it), but the merge ends: PR_CLOSED, not a deferral.
        self.setUp()
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH, state='CLOSED')
        result, gh = self.merge()
        self.assertEqual((result.status, gh.calls),
                         (orchestration.SKIPPED, []))
        self.assertIn('|META|pr-auto-merge|skip|PR_CLOSED: PR 12 ',
                      self.text())
        self.assertNotIn(PAIR, self.rec.facts_of(TID)['pr_settled'])

    def test_bn5_a_verify_read_that_times_out_waits(self):
        import subprocess
        from fleetd import helper
        self.ticket()
        calls = []

        def times_out(repo, number, timeout):
            calls.append((repo, number, timeout))
            with mock.patch.object(helper, 'run_helper', side_effect=(
                    subprocess.TimeoutExpired('gh', timeout))):
                return f.read_pr_gh(repo, number, timeout)
        self.rec._pr_read = times_out
        result, gh = self.merge()
        self.assertEqual(calls, [('o/app', 12, 30)])
        self.assertEqual((result.status, gh.calls),
                         (orchestration.SKIPPED, []))
        self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: PR 12 ',
                      self.text())
        self.assertIn((TID, 0, PAIR), self.rec._backoff)


class DeferredMergeRecorder(_Base):
    """Slice 5 review M3 with a real recorder: a retry of a deferred merge
    works for a ticket whose run has ended, and the recorder answers what
    the restart rebuild asks."""

    def test_a_retry_judges_an_ended_ticket(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        self.rec._active.discard(TID)          # the run ended
        result, _ = self.merge()
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertIn('PR_UNVERIFIED', self.text())
        self.assertEqual(self.env.gh.calls, [])
        with mock.patch.object(orchestration, '_gh', _Gh()) as gh, \
                mock.patch.object(orchestration, 'epic_checks',
                                  lambda *_a, **_kw: ('', '')):
            result = orchestration.run_auto_merge(
                {'kind': 'auto_merge'},
                {'tid': TID, 'LOG_FILE': str(self.log_path),
                 'autonomy': 'auto', 'complexity': 'simple',
                 'integration_branch': '', 'merge_policy': '',
                 'control_facts': self.rec, 'merge_retry': True},
                lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(result.status, orchestration.OK, self.text())
        self.assertEqual(len(gh.merges()), 1)

    def test_line_tickets_and_epoch_floor(self):
        fresh = self.env.recorder()
        self.assertIsNone(fresh.line_tickets('merge-attempt'))
        self.assertIsNone(fresh.epoch_floor(TID))
        self.ticket()
        self.assertEqual(self.rec.line_tickets('merge-attempt'), [])
        self.rec.line_written(TID, 'merge-attempt',
                              'META|pr-auto-merge|info|deferred: x',
                              {'generation': 4})
        self.assertEqual(self.rec.line_tickets('merge-attempt'), [TID])
        self.assertEqual(self.rec.line_notes(TID, 'merge-attempt')[-1]
                         ['generation'], 4)
        self.assertIsNone(self.rec.epoch_floor(TID))
        with self.rec._lock:
            self.rec.index.tickets[TID] = (
                self.rec.index.tickets[TID].next_epoch())
            self.rec.index.tickets[TID].floor_gen = 9
        self.assertEqual(self.rec.epoch_floor(TID), 9)

    def test_spawn_positions(self):
        # Round 4 (R4-1): a give-up mark ends only at a spawn of a new run,
        # judged from the spawns' positions and generations.
        fresh = self.env.recorder()
        self.assertIsNone(fresh.spawn_positions(TID))
        self.ticket()
        with self.rec._lock:
            self.rec.index.spawns[TID] = {('STEP_6', 3): None,
                                          ('STEP_5', 2): 'p',
                                          ('STEP_4_6', 1): None}
        self.assertEqual(self.rec.spawn_positions(TID),
                         [('STEP_4_6', 1), ('STEP_5', 2), ('STEP_6', 3)])
        self.assertEqual(self.rec.spawn_positions('OTHER-1'), [])

    def test_a_give_up_note_keeps_its_pull_request(self):
        # Round 4 (R4-3): the frozen pair is note data (`ext`), so a
        # restart rebuilds the mark with it; a bad value drops the note.
        self.ticket()
        self.assertTrue(self.rec.line_written(
            TID, 'merge-attempt', 'META|pr-auto-merge|warn|left for a '
            'person: x', {'generation': 4, 'pr_repo': 'acme/web',
                          'pr_number': 12}))
        last = self.rec.line_notes(TID, 'merge-attempt')[-1]
        self.assertEqual((last['pr_repo'], last['pr_number']),
                         ('acme/web', 12))
        for bad in ({'pr_repo': 'no-slash'}, {'pr_repo': 'a/b\nc'},
                    {'pr_number': 0}, {'pr_number': '12'},
                    {'pr_number': True}):
            with self.subTest(bad=bad):
                self.assertFalse(self.rec.line_written(
                    TID, 'merge-attempt', 'META|pr-auto-merge|warn|x', bad))


class LedgerFault(_Base):
    """Slice 5 review R2-3 (design D4): a ledger that faults before fleetd
    read it once means today's inputs for the merge and the feedback
    check, with the fault's one notice; "not read yet, no fault" waits; a
    fault after a read keeps the facts already read."""

    def _unread(self):
        self.log_path.write_text('\n'.join(self.head + [_pr(12)]
                                           + _review()) + '\n')
        self.rec = self.env.recorder()   # never drained: not read

    def test_a_fault_before_the_first_read_is_today_s_inputs(self):
        self._unread()
        self.assertFalse(self.rec.faulted_unread())
        self.rec._fault('LEDGER_UNREADABLE')
        self.assertTrue(self.rec.faulted_unread())
        for _ in range(2):
            result, gh = self.merge(_Gh(cross=None))
            self.assertEqual(result.status, orchestration.OK, self.text())
            self.assertEqual(len(gh.merges()), 1)
            # The read is the flag-off one: no control fields (the base is
            # always asked, auto-mode-epic-child-merge D5).
            self.assertEqual(gh.views()[0][-1],
                             'headRefName,state,baseRefName,headRefOid')
        self.assertEqual(self.env.gh.calls, [])
        # One notice for the fault (the recorder's own), none per merge.
        self.assertEqual(len(self.env.notices), 1, self.env.notices)
        self.assertNotIn('PR_UNVERIFIED', self.text())

    def test_a_bad_deployment_file_is_never_today_s_inputs(self):
        """control-enforcement E1, review R1: such a file begins no ledger.
        A merge, the feedback check's recorder and the merge-poll sweep keep
        to fleetd's facts, and so wait."""
        self._unread()
        self.rec._untrusted = True
        self.rec.drain_once()
        self.assertFalse((self.env.root / 'control-ledger').exists())
        self.assertEqual(self.rec.state, 'fault')
        ctx = {'control_facts': self.rec}
        self.assertIs(orchestration.control_recorder(ctx), self.rec)
        result, gh = self.merge(_Gh(base=None, cross=None))
        self.assertEqual((result.status, gh.calls),
                         (orchestration.SKIPPED, []))
        self.assertIn("PR_UNVERIFIED: PR 12: fleetd's facts are not read "
                      "yet", self.text())
        sup = sup_mod.Supervisor.__new__(sup_mod.Supervisor)
        sup._facts = self.rec
        self.assertFalse(sup._merge_poll_faulted_unread())
        # A gate that passes is run again later, not believed.
        self.assertEqual(self.rec.gate(TID, 'entry-gate', 0, 1, 'STEP_2_5',
                                       self.env.obs()), 'hold')
        # Also when a ledger is there and faults before the first read.
        self.rec._fault('LEDGER_UNREADABLE')
        self.assertIs(orchestration.control_recorder(ctx), self.rec)
        text = self.env.notices[-1][-1]
        self.assertNotIn("today's rule", text)
        self.assertIn('No worker starts', text)

    def test_the_fault_notice_says_what_it_means_for_merges(self):
        # Round 3 (R3-2): before the first read the notice says the merge
        # and merge-poll's close follow today's rule; after a read it does
        # not (the facts read are kept).
        self._unread()
        self.rec._fault('LEDGER_UNREADABLE')
        self.assertIn("merge-poll close of merged tickets follow today's "
                      "rule", self.env.notices[-1][-1])
        self.ticket()
        self.rec._fault('LEDGER_OTHER')
        self.assertNotIn('merge-poll close', self.env.notices[-1][-1])

    def test_not_read_with_no_fault_waits(self):
        self._unread()
        result, gh = self.merge()
        self.assertEqual((result.status, gh.calls),
                         (orchestration.SKIPPED, []))
        self.assertIn("PR_UNVERIFIED: PR 12: fleetd's facts are not read "
                      "yet", self.text())
        self.assertEqual(self.env.notices, [])

    def test_a_fault_after_a_read_keeps_the_facts(self):
        self.ticket()
        self.rec._pr_read = None            # nothing verifies now
        self.rec._fault('LEDGER_UNREADABLE')
        self.assertFalse(self.rec.faulted_unread())
        result, gh = self.merge()
        self.assertEqual((result.status, gh.merges()),
                         (orchestration.SKIPPED, []))
        self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: PR 12 ',
                      self.text())

    def test_the_feedback_check_follows_the_same_rule(self):
        self._unread()
        self.rec._fault('LEDGER_UNREADABLE')
        calls = []
        ctx = {'tid': TID, 'LOG_FILE': str(self.log_path),
               'control_facts': self.rec}
        with mock.patch.object(
                orchestration._router_step, 'pr_feedback_check',
                side_effect=lambda *a, **k: calls.append(a) or
                orchestration._router_step.PrFeedback(True, 'STEP_6', '')):
            result = orchestration.run_pr_feedback_check(
                {'kind': 'pr_feedback_check'}, ctx, lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(result.detail, 'STEP_6')
        self.assertEqual(len(calls), 1)

    def test_no_repository_in_the_log_says_so(self):
        self.ticket()
        self.log_path.write_text('\n'.join(
            line for line in self.text().splitlines()
            if '|META|pr-created|' not in line) + '\n')
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertIn('PR_UNVERIFIED: PR 12: the log names no repository '
                      'for it, so fleetd cannot verify it', self.text())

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
            MERGE_POLL_CONTROL_LIMIT=sup_mod.Supervisor.MERGE_POLL_CONTROL_LIMIT,
            _merge_poll_given_up_env=lambda: '')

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
        self.assertTrue(env['MERGE_POLL_CONTROL_PRS'].startswith(
            f'{TID}:o/app:12:'), env['MERGE_POLL_CONTROL_PRS'])
        self.assertNotIn(',', env['MERGE_POLL_CONTROL_PRS'])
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
        self.assertTrue(env['MERGE_POLL_CONTROL_PRS'].startswith(
            f'{TID}:o/app:12:'), env['MERGE_POLL_CONTROL_PRS'])
        self.assertNotIn(',', env['MERGE_POLL_CONTROL_PRS'])
        self.assertEqual(self.env.gh.calls, [PAIR])
        self.assertFalse(facts_file.exists())

    def test_f17c_an_unknown_head_is_left_out(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head('feat/other')
        sup = self._sup()
        with mock.patch('sys.stderr'):
            env = self._env(sup, self._runs(sup._state_dir, self.RUN))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], '')

    def test_a_runs_only_merged_record_leaves_the_pair_a_candidate(self):
        """Review S5: a merged kind:"merge" record in runs.jsonl with no
        copy in the control file (a forged one, or a sweep whose control
        append failed) does not end the candidate: fleetd verifies it and
        the sweep observes it again. Closing still needs the control
        file's own merged observation (bash, test-merge-poll.sh)."""
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        sup = self._sup()
        forged = {'kind': 'merge', 'tid': TID, 'pr': 12, 'repo': 'o/app',
                  'state': 'merged', 'observed_at': '2099-01-01T00:00:00Z'}
        env = self._env(sup, self._runs(sup._state_dir, self.RUN, forged))
        self.assertTrue(env['MERGE_POLL_CONTROL_PRS'].startswith(
            f'{TID}:o/app:12:'))
        self.assertEqual(self.env.gh.calls, [PAIR])

    def test_a_merge_record_with_its_control_copy_ends_the_candidate(self):
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        sup = self._sup()
        seen = {'kind': 'merge', 'tid': TID, 'pr': 12, 'repo': 'o/app',
                'state': 'closed', 'observed_at': '2099-01-01T00:00:00Z'}
        obs = Path(sup_mod._control_state.path(
            'merge-observations', sup._state_dir))
        obs.parent.mkdir(parents=True, exist_ok=True)
        obs.write_text(json.dumps(dict(seen, epoch_since=None)) + '\n')
        env = self._env(sup, self._runs(sup._state_dir, self.RUN, seen))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], '')
        self.assertEqual(self.env.gh.calls, [])

    def test_the_epoch_since_rides_with_the_pair(self):
        """Review S2: `merge_facts`' `epoch_since` is the item's fourth
        part; a value not in YYYY-MM-DDTHH:MM:SSZ form gives an empty one
        (bash then closes nothing)."""
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        self.rec._verify_for_use(TID, 'o/app', 12, 5, False)
        real = self.rec.merge_facts
        for since, want in (('2026-12-01T10:00:00Z', '2026-12-01T10:00:00Z'),
                            ('2026-12-01 10:00', ''), (None, ''),
                            ('a,b', '')):
            def facts(tid, since=since):
                out = dict(real(tid))
                out['epoch_since'] = since
                return out
            sup = self._sup()
            with mock.patch.object(self.rec, 'merge_facts', facts):
                env = self._env(sup, self._runs(sup._state_dir, self.RUN))
            self.assertEqual(env['MERGE_POLL_CONTROL_PRS'],
                             f'{TID}:o/app:12:{want}')

    def test_a_run_past_the_age_limit_is_not_read(self):
        """Review S3: a pair whose run ended more than 14 days ago needs no
        verification read (the bash sweep writes it stale)."""
        self.ticket()
        self.env.gh.answers[PAIR] = _head(BRANCH)
        sup = self._sup()
        old = dict(self.RUN, ended_at='2000-01-01T00:00:00Z')
        env = self._env(sup, self._runs(sup._state_dir, old))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], '')
        self.assertEqual(self.env.gh.calls, [])

    def test_before_the_first_ledger_read_the_set_is_empty(self):
        self.rec = self.env.recorder()
        sup = self._sup()
        env = self._env(sup, self._runs(sup._state_dir, self.RUN))
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'], '')



# ── the merge-poll pair list and its read slots (review S3, S4, A-N2) ──

class MergePollPairs(unittest.TestCase):

    def setUp(self):
        import tempfile
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(__import__('shutil').rmtree, self.tmp, True)
        self.runs = self.tmp / 'runs.jsonl'
        self.obs = self.tmp / 'merge-observations.jsonl'

    def _write(self, path, *lines):
        path.write_text(''.join(
            (ln if isinstance(ln, str) else json.dumps(ln)) + '\n'
            for ln in lines))

    def test_a_bad_tid_line_never_empties_the_set(self):
        good = {'kind': 'run', 'tid': 'TST-1', 'pr': {'pr': 3, 'repo': 'o/a'}}
        self._write(self.runs,
                    {'kind': 'run', 'tid': ['x'], 'pr': {'pr': 4,
                                                          'repo': 'o/a'}},
                    {'kind': 'merge', 'tid': {'a': 1}, 'state': 'merged'},
                    {'kind': 'run', 'tid': 7, 'pr': {'pr': 5, 'repo': 'o/a'}},
                    {'kind': 'run', 'tid': 'bad tid!', 'pr': {'pr': 6,
                                                               'repo': 'o/a'}},
                    good,
                    {'kind': 'merge', 'tid': 'TST-1', 'state': ['merged']})
        self._write(self.obs, {'kind': 'merge', 'tid': [1], 'state': 'merged',
                               'observed_at': '2099-01-01T00:00:00Z'})
        self.assertEqual(
            sup_mod._merge_poll_control_pairs(self.runs, self.obs),
            [('TST-1', 'o/a', 3)])

    def test_a_refused_runs_read_is_said(self):
        refused = sup_mod._worker_file.Result(False, None, 'oversize')
        err = __import__('io').StringIO()
        with mock.patch.object(sup_mod._worker_file, 'read_text_path',
                               return_value=refused), \
                mock.patch('sys.stderr', err):
            pairs = sup_mod._merge_poll_control_pairs(
                self.tmp / 'over-limit-runs.jsonl', self.obs)
        self.assertEqual(pairs, [])
        self.assertIn('merge-poll read refused (oversize)', err.getvalue())

    def test_a_slot_is_spent_only_on_a_real_read(self):
        """Pairs that answer without a read (back-off, budget, no branch
        record) leave the slots to later pairs."""
        tids = ['TST-A', 'TST-B', 'TST-C', 'TST-D', 'TST-E']
        self._write(self.runs, *[
            {'kind': 'run', 'tid': t, 'pr': {'pr': 1, 'repo': 'o/a'}}
            for t in tids])
        calls = []

        class Rec:
            counts = {'pr_reads': 0}

            def merge_facts(self, tid):
                return {'prs_verified': [], 'pr_settled': {},
                        'epoch_since': '2026-12-01T00:00:00Z'}

            def verify_for_use(self, tid, repo, number, timeout,
                               inactive_ok):
                calls.append(tid)
                if tid in ('TST-A', 'TST-B'):
                    return f.PR_UNVERIFIED, None
                self.counts['pr_reads'] += 1
                return f.PR_VERIFIED, {'state': 'OPEN'}

        state = self.tmp / 'state'
        state.mkdir()
        (state / 'runs.jsonl').write_text(self.runs.read_text())
        sup = sup_mod.Supervisor.__new__(sup_mod.Supervisor)
        sup._facts = Rec()
        sup._state_dir = state
        with mock.patch('sys.stderr'):
            env = sup._merge_poll_control_env(state / 'runs.jsonl')
        self.assertEqual(calls, ['TST-A', 'TST-B', 'TST-C', 'TST-D'])
        self.assertEqual(env['MERGE_POLL_CONTROL_PRS'],
                         'TST-C:o/a:1:2026-12-01T00:00:00Z,'
                         'TST-D:o/a:1:2026-12-01T00:00:00Z')

    def test_parity_with_bash_merge_poll_candidates(self):
        """The same runs.jsonl and control file: Python's pairs (from
        runs.jsonl) equal bash `merge_poll_candidates`' under the control
        rules, whatever the set holds."""
        import shutil
        import subprocess
        if shutil.which('jq') is None or shutil.which('bash') is None:
            self.skipTest('needs bash and jq')
        now = '2099-01-01T00:00:00Z'

        def run(t, pr=1, repo='o/a', **kw):
            return dict({'kind': 'run', 'tid': t, 'ended_at': now,
                         'pr': ({'pr': pr, 'repo': repo} if pr else None)},
                        **kw)

        def merge(t, state, at, pr=1, repo='o/a'):
            return {'kind': 'merge', 'tid': t, 'pr': pr, 'repo': repo,
                    'state': state, 'observed_at': at}

        copied_closed = merge('P-3', 'closed', '2099-01-01T00:00:03Z')
        copied_old_merged = merge('P-7', 'merged', '2000-01-01T00:00:00Z')
        events = [
            run('P-1'),                                     # candidate
            run('P-2', pr=None),                            # no pull request
            run('P-3'), copied_closed,                      # ended (copied)
            run('P-4'), merge('P-4', 'merged', now),        # runs.jsonl alone
            run('P-5'), merge('P-5', 'open', now),          # open: candidate
            merge('P-6', 'merged', now), run('P-6'),        # merge before run
            run('P-7'), copied_old_merged,                  # ended (copied)
            run('P-8', pr=2), run('P-8', pr=3),             # latest run wins
        ]
        self._write(self.runs, *events)
        self._write(self.obs, copied_closed, copied_old_merged)
        py = sup_mod._merge_poll_control_pairs(self.runs, self.obs)
        script = TICKET_AUTO_LIB / 'merge-poll.sh'
        every = ','.join(f'{t}:{r}:{n}' for t, r, n in py) + \
            ',P-3:o/a:1,P-7:o/a:1'
        # Round 2 (N-a): the same answer with every pair in the set, with
        # none, and with the runs-only P-4 out of it: a terminal runs.jsonl
        # record ends a candidate only with its control copy, in or out of
        # the set.
        for prs in (every, '', 'P-1:o/a:1,P-5:o/a:1'):
            out = subprocess.run(
                ['bash', '-c', 'source "$1" && merge_poll_candidates "$2"',
                 'x', str(script), str(self.runs)],
                capture_output=True, text=True, timeout=60, check=True,
                env={'PATH': __import__('os').environ.get('PATH', ''),
                     'FLEET_CONTROL_FACTS_DIR': str(self.tmp / 'facts'),
                     'MERGE_POLL_CONTROL_FILE': str(self.obs),
                     'MERGE_POLL_CONTROL_PRS': prs})
            sh = sorted((c['tid'], c['pr']['repo'], c['pr']['pr'])
                        for c in json.loads(out.stdout))
            self.assertEqual(sorted(py), sh, prs)
        self.assertEqual(sorted(t for t, _r, _n in py),
                         ['P-1', 'P-4', 'P-5', 'P-6', 'P-8'])

if __name__ == '__main__':
    unittest.main()
