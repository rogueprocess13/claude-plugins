"""Pull requests and the branch fact (control-recorded-facts, slice 4a).

`facts.verify_pr` and each of its outcomes, the `pr-verify` helper read,
the back-off and the per-pass read cap, the seen and verified sets and
their rebuild from the ledger (a seen note never stands for a verified
one), the `branch` fact, `branch-changed` notes with their cap and their
one notice, and fleetd with the setting off reading nothing.

Catalogue ids (design "New tests for the catalogue"): F4 (the outcomes that
need no merge), F17c and F17f (set membership), F17e, F23, F23b, F23c, F24,
F24c, F24d, F24e. The merge and close assertions of F4/F17 are slice 5.

No network: every GitHub read is a stub (`pr_read`, or `helper.run_helper`
replaced for the `pr-verify` id only).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_facts_prs.py -v
"""

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts as f  # noqa: E402
from fleetd import helper  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd.tests.test_facts import TID, _Env, _line  # noqa: E402

BRANCH = {'ticket': 'feat/TST-7-x', 'base': 'develop', 'integration': ''}
EPIC = {'ticket': 'feat/TST-7-x', 'base': 'epic/E-1',
        'integration': 'epic/E-1'}


def _ctx(ticket='feat/TST-7-x', base='develop', integration=''):
    return _line(f'META|branch-context|info|base={base};'
                 f'integration={integration};source=default;'
                 f'ticket={ticket};uat-policy=per-ticket;merge-policy=')


def _pr(number, repo='o/app'):
    return _line(f'META|pr-created|info|{{"pr":{number},"repo":"{repo}"}}')


class _GitHub:
    """A stub of fleetd's read: `answers[(repo, number)]` is a dict, None
    (the read fails) or a list of those, one per read."""

    def __init__(self, answers=None):
        self.answers = dict(answers or {})
        self.calls = []

    def __call__(self, repo, number, timeout):
        self.calls.append((repo, number))
        answer = self.answers.get((repo, number))
        if isinstance(answer, list):
            return answer.pop(0) if answer else None
        return answer


# merge-at-reviewed-commit: the head commit every stub read answers, and the
# one the reviews of the merge tests record.
OID = 'd' * 40


def _head(head, base='develop', state='OPEN', cross=False, oid=OID):
    return {'head': head, 'base': base, 'state': state, 'cross': cross,
            'oid': oid}


class _Clock:
    def __init__(self, now=1000.0):
        self.now = now

    def __call__(self):
        return self.now


class _PrEnv(_Env):
    """`_Env` with a GitHub stub and a clock."""

    def __init__(self, test, gh=None, **kw):
        super().__init__(test, **kw)
        self.gh = gh if gh is not None else _GitHub()
        self.clock = _Clock()

    def recorder(self, read=True):
        return f.Recorder(
            self.ledger_dir, self.pending, self.facts_dir,
            repos_root=lambda tid: str(self.repos),
            manifest=lambda tid: self.manifest,
            worker_seen=lambda tid, gen: self.seen.get((tid, gen), False),
            position_of=lambda tid: self.position.get(tid, ''),
            latest_generation=lambda tid: self.latest.get(tid),
            notify=lambda tid, text: self.notices.append((tid, text)),
            log=self.lines.append, threaded=False, clock=self.clock,
            pr_read=self.gh if read else None)

    def to_review(self, rec, log, generation=4):
        """First dispatch (epoch 0) and a reap of STEP_4_5 whose bracket
        holds `log`'s pull requests."""
        rec.first_dispatch(TID, 1, self.obs(log[:1], whole=True))
        rec.drain_once()
        rec.reaped(TID, 'STEP_4_5', generation,
                   self.obs(log, step='STEP_4_5', bracket=log))
        rec.drain_once()


# ── the reviewed commit (merge-at-reviewed-commit, D7) ─────────────────────

def _reviewed_log(commit=OID, base='develop', number=12):
    """The review run of STEP_4_6: the record of `commit` on `base`."""
    return [_line('PR-REVIEW|find-pr|start|Finding PR'),
            _line(f'META|pr-reviewed|info|o/app#{number} {commit} {base}'),
            _line(f'PR-REVIEW|checkout-pr|done|{number}'),
            _line('PR-REVIEW|pr-review|done|OK — Verdict: fine')]


class TicketEnvironment(unittest.TestCase):
    """The branch record's environment in the facts file
    (`CONTROL_TICKET_ENV`) and in the merge's input."""

    def test_a_later_log_line_does_not_empty_it(self):
        env = _PrEnv(self, _GitHub())
        rec = env.recorder()
        env.to_review(rec, [_ctx() + ';env=demo'])
        self.assertEqual(env.facts_file()['CONTROL_TICKET_ENV'], 'demo')
        whole = [_ctx() + ';env=demo', _ctx() + ';env=']
        rec.reaped(TID, 'STEP_4_6', 5, env.obs(whole, step='STEP_4_6',
                                               bracket=whole[1:]))
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_TICKET_ENV'], 'demo')
        self.assertEqual(orchestration._control_env(rec.merge_facts(TID)),
                         'demo')
        # A rebuild from the ledger keeps it.
        again = env.recorder(read=False)
        again.drain_once()
        self.assertEqual(again.merge_facts(TID)['branch_ext']['env'], 'demo')

    def test_none_and_not_known_are_empty(self):
        for tail in (';env=', ''):
            with self.subTest(tail=tail):
                env = _PrEnv(self, _GitHub())
                rec = env.recorder()
                env.to_review(rec, [_ctx() + tail])
                self.assertEqual(env.facts_file()['CONTROL_TICKET_ENV'], '')


class ReviewedFact(unittest.TestCase):
    """fleetd's own read of the reviewed pull request at the review's reap,
    against the log's record: `match` or `stale`, kept in the ledger and
    the facts file (`CONTROL_REVIEWED`)."""

    def _reviewed(self, env, rec, log):
        env.to_review(rec, [_ctx(), _pr(12)])
        whole = [_ctx(), _pr(12)] + log
        rec.reaped(TID, 'STEP_4_6', 5,
                   env.obs(whole, step='STEP_4_6', bracket=log))
        rec.drain_once()

    def test_a_read_that_equals_the_record_is_a_match(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        self.assertEqual(rec.facts_of(TID)['reviewed'], {
            ('o/app', 12): {'repo': 'o/app', 'commit': OID,
                            'base': 'develop',
                            'state': f.REVIEWED_MATCH, 'review': 5}})
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         f'o/app#12:{OID}:develop')
        self.assertEqual(rec.merge_facts(TID)['reviewed'],
                         [['o/app', 12, OID, 'develop']])
        notes = [n for n in env.notes_of() if n['fact'] == f.FACT_REVIEWED]
        self.assertEqual([n['value']['state'] for n in notes],
                         ['unread', 'match'])
        # A rebuild from the ledger keeps it.
        again = env.recorder(read=False)
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['reviewed'],
                         rec.facts_of(TID)['reviewed'])

    def test_a_head_pushed_after_the_review_is_stale(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head(
            'feat/TST-7-x', oid='f' * 40)}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         'o/app#12:stale')
        self.assertEqual(rec.merge_facts(TID)['reviewed'],
                         [['o/app', 12, 'stale']])
        # The first read of a record stands: the merge's own later read of
        # the commit the record names never makes it a match.
        self.assertEqual(rec.reviewed_seen(TID, 'o/app', 12, OID, 'develop',
                                           OID, 'develop'), 'stale')
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         'o/app#12:stale')

    def test_another_base_is_stale(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head(
            'feat/TST-7-x', base='main')}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         'o/app#12:stale')

    def test_a_failed_read_stores_the_record_and_the_merge_read_fills_it(
            self):
        env = _PrEnv(self, _GitHub({('o/app', 12): [
            _head('feat/TST-7-x'), None]}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        # The reap stored the record; unread is no match.
        self.assertEqual(rec.facts_of(TID)['reviewed'], {
            ('o/app', 12): {'repo': 'o/app', 'commit': OID,
                            'base': 'develop',
                            'state': f.REVIEWED_UNREAD, 'review': 5}})
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         'o/app#12:stale')
        self.assertEqual(rec.merge_facts(TID)['reviewed'],
                         [['o/app', 12, 'stale']])
        self.assertEqual(rec.reviewed_seen(TID, 'o/app', 12, OID, 'develop',
                                           OID, 'develop'), 'match')
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         f'o/app#12:{OID}:develop')

    def test_a_record_rewritten_after_the_review_is_never_taken(self):
        # Security review: a worker that rewrites the log's record after
        # the review's reap cannot make its own commit the fact.
        other = 'a' * 40
        env = _PrEnv(self, _GitHub({('o/app', 12): [
            _head('feat/TST-7-x'), None]}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        self.assertEqual(rec.reviewed_seen(TID, 'o/app', 12, other,
                                           'develop', other, 'develop'), '')
        self.assertEqual(rec.reviewed_seen(TID, 'o/app', 12, OID, 'main',
                                           OID, 'main'), '')
        self.assertEqual(rec.facts_of(TID)['reviewed'][('o/app', 12)][
            'state'], f.REVIEWED_UNREAD)
        self.assertEqual(rec.merge_facts(TID)['reviewed'],
                         [['o/app', 12, 'stale']])

    def test_no_stored_fact_is_not_recorded_at_the_merge(self):
        # A record the review's reap never stored (for example a ticket
        # under way when the flag was turned on) gets no fact from the
        # merge's read: the merge sends it back to review.
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        self.assertEqual(rec.reviewed_seen(TID, 'o/app', 12, OID, 'develop',
                                           OID, 'develop'), '')
        self.assertEqual(rec.facts_of(TID)['reviewed'], {})

    def test_a_reap_of_the_same_generation_keeps_a_stale(self):
        other = 'a' * 40
        env = _PrEnv(self, _GitHub({('o/app', 12): [
            _head('feat/TST-7-x', oid=other), _head('feat/TST-7-x',
                                                   oid=other)]}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         'o/app#12:stale')
        # The same review generation again, now with the pushed commit as
        # its record: the stale stands.
        log = _reviewed_log(commit=other)
        rec.reaped(TID, 'STEP_4_6', 5, env.obs(
            [_ctx(), _pr(12)] + log, step='STEP_4_6', bracket=log))
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         'o/app#12:stale')
        self.assertEqual(rec.facts_of(TID)['reviewed'][('o/app', 12)][
            'commit'], OID)

    def test_a_later_review_replaces_the_fact(self):
        other = 'a' * 40
        env = _PrEnv(self, _GitHub({('o/app', 12): [
            _head('feat/TST-7-x'), _head('feat/TST-7-x'),
            _head('feat/TST-7-x', oid=other)]}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        log = _reviewed_log() + _reviewed_log(commit=other)
        rec.reaped(TID, 'STEP_4_6', 6, env.obs(
            [_ctx(), _pr(12)] + log, step='STEP_4_6', bracket=log))
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         f'o/app#12:{other}:develop')

    def _reap_review(self, env, rec, gen, log, review_lines=True):
        whole = [_ctx(), _pr(12)] + log
        rec.reaped(TID, 'STEP_4_6', gen, env.obs(
            whole, step='STEP_4_6', bracket=log,
            **({} if review_lines else {'review_lines': None})))
        rec.drain_once()

    def test_a_record_before_the_bracket_is_not_this_review_s(self):
        # Security review (provenance): a record the reaped worker did not
        # write in its own bracket never binds the fact to its generation.
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        before = _reviewed_log()
        log = [_line('PR-REVIEW|find-pr|start|Finding PR'),
               _line('PR-REVIEW|pr-review|done|OK — fine')]
        whole = [_ctx(), _pr(12)] + before + log
        rec.reaped(TID, 'STEP_4_6', 5,
                   env.obs(whole, step='STEP_4_6', bracket=log))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['reviewed'], {})
        self.assertEqual(rec.merge_facts(TID)['reviewed'], [])

    def test_no_provenance_records_nothing(self):
        # An adopted worker or a log rewritten before the offset.
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        self._reap_review(env, rec, 5, _reviewed_log(), review_lines=False)
        self.assertEqual(rec.facts_of(TID)['reviewed'], {})

    def test_a_new_review_with_no_record_makes_the_fact_stale(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        self.assertEqual(rec.merge_facts(TID)['reviewed'],
                         [['o/app', 12, OID, 'develop']])
        log = [_line('PR-REVIEW|find-pr|start|Finding PR'),
               _line('PR-REVIEW|pr-review|done|OK — fine')]
        self._reap_review(env, rec, 6, log)
        self.assertEqual(rec.merge_facts(TID)['reviewed'],
                         [['o/app', 12, 'stale']])
        # And an adopted review (no provenance) the same.
        env2 = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec2 = env2.recorder()
        self._reviewed(env2, rec2, _reviewed_log())
        self._reap_review(env2, rec2, 6, _reviewed_log(), review_lines=False)
        self.assertEqual(rec2.merge_facts(TID)['reviewed'],
                         [['o/app', 12, 'stale']])

    def test_a_review_of_unknown_generation_is_stale(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        rec._plan_reviewed(TID, None, 'STEP_4_6',
                           [['o/app', 12, OID, 'develop']])
        self.assertEqual(rec.facts_of(TID)['reviewed'][('o/app', 12)][
            'state'], f.REVIEWED_STALE)
        self.assertEqual(rec.reviewed_seen(TID, 'o/app', 12, OID, 'develop',
                                           OID, 'develop'), 'stale')

    def test_a_case_changed_repository_is_the_same_fact(self):
        # Security review (key normalisation): the same generation reaped
        # again with the repository's case changed keeps the stale.
        other = 'a' * 40
        env = _PrEnv(self, _GitHub({('o/app', 12): _head(
            'feat/TST-7-x', oid=other)}))
        rec = env.recorder()
        self._reviewed(env, rec, _reviewed_log())
        self.assertEqual(env.facts_file()['CONTROL_REVIEWED'],
                         'o/app#12:stale')
        log = [_line('PR-REVIEW|find-pr|start|Finding PR'),
               _line('META|pr-reviewed|info|O/App#12 ' + OID + ' develop'),
               _line('PR-REVIEW|pr-review|done|OK — fine')]
        self._reap_review(env, rec, 5, log)
        self.assertEqual(list(rec.facts_of(TID)['reviewed']), [('o/app', 12)])
        self.assertEqual(rec.merge_facts(TID)['reviewed'],
                         [['o/app', 12, 'stale']])
        # The merge's read under another case finds the same stale fact.
        self.assertEqual(rec.reviewed_seen(TID, 'O/APP', 12, OID, 'develop',
                                           OID, 'develop'), 'stale')

    def test_no_record_reads_nothing(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        calls = list(env.gh.calls)
        log = [_line('PR-REVIEW|find-pr|start|Finding PR'),
               _line('META|pr-reviewed|info|o/app#012 ' + OID + ' develop'),
               _line('PR-REVIEW|pr-review|done|OK — fine')]
        rec.reaped(TID, 'STEP_4_6', 5, env.obs(
            [_ctx(), _pr(12)] + log, step='STEP_4_6', bracket=log))
        rec.drain_once()
        self.assertEqual(env.gh.calls, calls)
        self.assertEqual(rec.facts_of(TID)['reviewed'], {})

    def test_the_note_shape(self):
        value = {'repo': 'o/app', 'number': 12, 'commit': OID,
                 'base': 'develop', 'state': 'match', 'review': 5}
        self.assertTrue(f._value_ok(f.FACT_REVIEWED, value))
        self.assertTrue(f._value_ok(f.FACT_REVIEWED,
                                    dict(value, review=None)))
        self.assertTrue(f._value_ok(f.FACT_REVIEWED,
                                    dict(value, state='unread')))
        no_review = dict(value)
        del no_review['review']
        for bad in (dict(value, state='ok'), dict(value, commit='abc'),
                    dict(value, review=0), dict(value, review='5'),
                    no_review,
                    dict(value, number=0), dict(value, base='-x'),
                    dict(value, repo='no-slash'), {**value, 'extra': 1}):
            with self.subTest(bad=bad):
                self.assertFalse(f._value_ok(f.FACT_REVIEWED, bad))


# ── verify_pr ───────────────────────────────────────────────────────────────

class VerifyPr(unittest.TestCase):
    """Each outcome of `facts.verify_pr` (F4's outcomes without the merge)."""

    def _verify(self, answer, branch=BRANCH, changed=()):
        return f.verify_pr('o/app', 12, branch, changed,
                           read=lambda r, n, t: answer)

    def test_head_and_base_match_verifies(self):
        self.assertEqual(self._verify(_head('feat/TST-7-x')).code,
                         f.PR_VERIFIED)
        # The base may be the record's integration branch.
        self.assertEqual(self._verify(_head('feat/TST-7-x', 'epic/E-1'),
                                      EPIC).code, f.PR_VERIFIED)

    def test_a_failed_read_or_no_branch_record_is_unverified(self):
        self.assertEqual(self._verify(None).code, f.PR_UNVERIFIED)
        self.assertEqual(self._verify({'head': '', 'base': 'x'}).code,
                         f.PR_UNVERIFIED)
        self.assertEqual(self._verify(_head('feat/TST-7-x'), None).code,
                         f.PR_UNVERIFIED)

        def boom(*_a):
            raise RuntimeError('gh crashed')
        self.assertEqual(f.verify_pr('o/app', 1, BRANCH, read=boom).code,
                         f.PR_UNVERIFIED)

    def test_another_head_or_base_is_unknown(self):
        self.assertEqual(self._verify(_head('feat/other')).code,
                         f.PR_UNKNOWN)
        # The head matches and the base is neither recorded branch.
        result = self._verify(_head('feat/TST-7-x', 'main'))
        self.assertEqual((result.code, result.head, result.base),
                         (f.PR_UNKNOWN, 'feat/TST-7-x', 'main'))

    def test_the_integration_branch_as_head_stays_out(self):
        # F17f.
        self.assertEqual(self._verify(_head('epic/E-1', 'develop'),
                                      EPIC).code, f.PR_INTEGRATION)

    def test_a_fork_is_unknown(self):
        # A cross-repository pull request's bare head name proves nothing.
        self.assertEqual(self._verify(_head('feat/TST-7-x',
                                            cross=True)).code, f.PR_UNKNOWN)
        self.assertEqual(self._verify({'head': 'feat/TST-7-x',
                                       'base': 'develop',
                                       'state': 'OPEN'}).code,
                         f.PR_UNVERIFIED)

    def test_state_open_verifies_merged_only_in_a_bracket(self):
        merged = _head('feat/TST-7-x', state='MERGED')
        self.assertEqual(self._verify(merged).code, f.PR_NOT_OPEN)
        self.assertEqual(f.verify_pr('o/app', 12, BRANCH, read=lambda *a:
                                     merged, in_bracket=True).code,
                         f.PR_VERIFIED)
        for state in ('CLOSED', '', 'DRAFT'):
            with self.subTest(state=state):
                self.assertEqual(f.verify_pr(
                    'o/app', 12, BRANCH, in_bracket=True,
                    read=lambda *a, s=state: _head('feat/TST-7-x',
                                                   state=s)).code,
                    f.PR_NOT_OPEN)
        self.assertEqual(self._verify(_head('feat/TST-7-x')).state, 'OPEN')

    def test_integration_of_a_kept_record_is_not_integration(self):
        # Only the `branch` fact's own integration branch stays out as
        # PR_INTEGRATION; a kept changed record comes from a worker line.
        changed = [{'ticket': 'feat/TST-7-y', 'base': 'release',
                    'integration': 'epic/X'}]
        self.assertEqual(self._verify(_head('epic/X', 'develop'),
                                      changed=changed).code, f.PR_UNKNOWN)
        self.assertEqual(self._verify(_head('epic/E-1', 'develop'),
                                      EPIC).code, f.PR_INTEGRATION)

    def test_a_kept_changed_record_matches_as_a_pair(self):
        # F24 and F24d (revision 11): head and base of one kept record.
        changed = [{'ticket': 'feat/TST-7-y', 'base': 'release',
                    'integration': ''}]
        self.assertEqual(self._verify(_head('feat/TST-7-y', 'release'),
                                      changed=changed).code,
                         f.PR_BRANCH_CHANGED)
        # A foreign head on the old base, a changed record present.
        self.assertEqual(self._verify(_head('feat/evil', 'develop'),
                                      changed=changed).code, f.PR_UNKNOWN)
        # The changed head on the old base: not a pair of one record.
        self.assertEqual(self._verify(_head('feat/TST-7-y', 'develop'),
                                      changed=changed).code, f.PR_UNKNOWN)


class ReadThroughTheHelperRow(unittest.TestCase):
    """`read_pr_gh` runs `gh` as an argument list through the `pr-verify`
    helper row; no shell, no prompt, no pager."""

    def test_the_call(self):
        done = subprocess.CompletedProcess(
            [], 0, json.dumps({'headRefName': 'feat/a', 'baseRefName': 'dev',
                               'state': 'MERGED',
                               'isCrossRepository': False}), '')
        with mock.patch.object(helper, 'run_helper',
                               return_value=done) as run:
            got = f.read_pr_gh('o/app', 12)
        # merge-at-reviewed-commit: `oid` '' when GitHub gave no head
        # commit of 40 lowercase hex.
        self.assertEqual(got, {'head': 'feat/a', 'base': 'dev',
                               'cross': False, 'state': 'MERGED', 'oid': ''})
        (helper_id, argv), options = run.call_args
        self.assertEqual(helper_id, 'pr-verify')
        self.assertEqual(helper_id, f.PR_VERIFY_HELPER)
        self.assertEqual(argv, ['gh', 'pr', 'view', '12', '--repo=o/app',
                                '--json', 'headRefName,baseRefName,state,'
                                'isCrossRepository,headRefOid'])
        self.assertEqual(options['env']['GH_PROMPT_DISABLED'], '1')
        self.assertEqual(options['env']['GH_PAGER'], 'cat')
        self.assertNotIn('shell', options)
        self.assertIn('pr-verify', helper.read_table())

    def test_failures_read_as_none(self):
        for proc in (subprocess.CompletedProcess([], 1, '{}', 'no auth'),
                     subprocess.CompletedProcess([], 0, 'not json', ''),
                     subprocess.CompletedProcess([], 0, '[]', ''),
                     subprocess.CompletedProcess([], 0, '{"state":"x"}', ''),
                     # No isCrossRepository: a fork cannot be told apart.
                     subprocess.CompletedProcess([], 0, json.dumps(
                         {'headRefName': 'a', 'baseRefName': 'b',
                          'state': 'OPEN'}), '')):
            with self.subTest(proc=proc), mock.patch.object(
                    helper, 'run_helper', return_value=proc):
                self.assertIsNone(f.read_pr_gh('o/app', 12))
        with mock.patch.object(helper, 'run_helper',
                               side_effect=subprocess.TimeoutExpired('gh', 30)):
            self.assertIsNone(f.read_pr_gh('o/app', 12))

    def test_a_dash_repository_stays_one_argument(self):
        # A repository name that starts with `-` is never an option of
        # `gh`: it is joined to `--repo=` in one argument.
        done = subprocess.CompletedProcess([], 1, '', '')
        with mock.patch.object(helper, 'run_helper',
                               return_value=done) as run:
            self.assertIsNone(f.read_pr_gh('-x/y', 12))
        (_helper_id, argv), _options = run.call_args
        self.assertIn('--repo=-x/y', argv)
        self.assertNotIn('-x/y', argv)

    def test_a_bad_pair_starts_nothing(self):
        with mock.patch.object(helper, 'run_helper') as run:
            self.assertIsNone(f.read_pr_gh('-x', 12))
            self.assertIsNone(f.read_pr_gh('o/app', 0))
            self.assertIsNone(f.read_pr_gh('o/app', True))
        run.assert_not_called()


# ── what a boundary reads ───────────────────────────────────────────────────

class Gather(unittest.TestCase):

    def test_branch_records_and_candidates(self):
        log = [_ctx(), _pr(12),
               _line('PR-REVIEW|checkout-pr|done|#13'),
               _ctx('feat/TST-7-y', 'release')]
        obs = f.gather(log, step='STEP_4', bracket=[])
        self.assertEqual(obs['branch_first'], BRANCH)
        self.assertEqual(obs['branch_last'],
                         {'ticket': 'feat/TST-7-y', 'base': 'release',
                          'integration': ''})
        self.assertEqual(obs['pr_candidates'], [['o/app', 12],
                                                ['o/app', 13]])
        self.assertNotIn('prs', obs)
        pre = f.gather([], preamble_branch=dict(EPIC))
        self.assertEqual(pre['branch_preamble'], EPIC)

    def test_a_checkout_number_needs_exactly_one_repository(self):
        log = [_pr(1, 'o/a'), _pr(2, 'o/b'),
               _line('PR-REVIEW|checkout-pr|done|7')]
        self.assertEqual(f.pr_candidates(log), [('o/a', 1), ('o/b', 2)])
        self.assertEqual(f.pr_candidates(
            [_line('PR-REVIEW|checkout-pr|done|7')]), [])

    def test_an_unusable_record_is_none(self):
        self.assertIsNone(f.branch_record('', 'develop', ''))
        # Nothing to verify against: no base and no integration branch.
        self.assertIsNone(f.branch_record('feat/a', '', ''))
        self.assertEqual(f.branch_record('feat/a', '', 'epic/E'),
                         {'ticket': 'feat/a', 'base': '',
                          'integration': 'epic/E'})
        self.assertIsNone(f.branch_record('feat/a b', 'develop', ''))
        self.assertIsNone(f.branch_record('feat/a', 'dev\nX=1', ''))
        self.assertEqual(f.branch_lines([_line(
            'META|branch-context|info|base=develop;ticket=')]), (None, None))
        self.assertNotIn('branch_preamble', f.gather(
            [], preamble_branch={'ticket': '', 'base': 'd',
                                 'integration': ''}))


class ExtShapes(unittest.TestCase):

    def _fact(self, **kw):
        ext = {'ticket': TID, 'fact': f.FACT_PRS,
               'value': {'repo': 'o/app', 'number': 3}, 'from': None,
               'source': f.SOURCE_VERIFIED, 'generation': 4,
               'position': 'STEP_4_5', 'epoch': 0, 'intent': '0' * 32}
        ext.update(kw)
        return ext

    def test_verified_is_a_source_of_pull_requests_only(self):
        self.assertIn('verified', f.SOURCES)
        self.assertTrue(f.fact_ext_ok(self._fact()))
        self.assertFalse(f.fact_ext_ok(self._fact(fact=f.FACT_MODE,
                                                  value='auto')))
        self.assertTrue(f.fact_ext_ok(self._fact(
            fact=f.FACT_BRANCH, value=dict(BRANCH), source='first-sight')))
        self.assertFalse(f.fact_ext_ok(self._fact(
            fact=f.FACT_BRANCH, value={'ticket': 'a b', 'base': '',
                                       'integration': ''},
            source='first-sight')))

    def test_branch_changed_and_pr_check_notes(self):
        good = {'ticket': TID, 'epoch': 0, 'generation': 3,
                'record': dict(BRANCH), 'intent': '0' * 32}
        self.assertTrue(f.branch_changed_ext_ok(good))
        self.assertFalse(f.branch_changed_ext_ok({**good, 'x': 1}))
        self.assertFalse(f.branch_changed_ext_ok(
            {**good, 'record': {'ticket': ''}}))
        check = {'ticket': TID, 'epoch': 0, 'generation': None,
                 'repo': 'o/app', 'number': 3, 'code': f.PR_UNKNOWN,
                 'head': 'feat/x', 'base': '?'}
        self.assertTrue(f.pr_check_ext_ok(check))
        self.assertFalse(f.pr_check_ext_ok({**check, 'code': 'verified'}))
        self.assertFalse(f.pr_check_ext_ok({**check, 'head': 'a b'}))
        self.assertTrue(f.pr_check_ext_ok({**check,
                                           'code': f.PR_NOT_OPEN}))
        roll = {**good, 'previous': {'ticket': 'feat/o', 'base': 'develop',
                                     'integration': ''}}
        self.assertTrue(f.branch_changed_ext_ok(roll))
        self.assertFalse(f.branch_changed_ext_ok(
            {**good, 'previous': {'ticket': ''}}))

    def test_bracket_and_state_on_pull_request_notes_only(self):
        self.assertTrue(f.fact_ext_ok(self._fact(bracket=True,
                                                 pr_state='MERGED')))
        self.assertFalse(f.fact_ext_ok(self._fact(bracket=False)))
        self.assertFalse(f.fact_ext_ok(self._fact(pr_state='WEIRD')))
        self.assertFalse(f.fact_ext_ok(self._fact(
            fact=f.FACT_MODE, value='auto', source='boundary',
            bracket=True)))


# ── the recorder ────────────────────────────────────────────────────────────

class SeenAndVerified(unittest.TestCase):

    def test_in_bracket_pair_is_verified_by_the_read(self):
        # F17e and F23b: the ticket's own pull request, recorded in its
        # STEP_4_5 bracket, is listed only after fleetd's read matched it;
        # a rebuild from the ledger keeps it verified.
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        facts = rec.facts_of(TID)
        self.assertEqual(facts['branch'], BRANCH)
        self.assertEqual(facts['prs_seen'], [('o/app', 12)])
        self.assertEqual(facts['prs_verified'], [('o/app', 12)])
        self.assertEqual(env.facts_file()['CONTROL_PRS'], 'o/app:12')
        verified = [n for n in env.notes_of()
                    if n['fact'] == f.FACT_PRS
                    and n['source'] == f.SOURCE_VERIFIED]
        self.assertEqual(len(verified), 1)
        again = env.recorder(read=False)
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['prs_verified'],
                         [('o/app', 12)])
        self.assertEqual(again.facts_of(TID)['branch'], BRANCH)

    def test_a_slice_2_ledger_rebuilds_as_seen(self):
        # F23: notes written with no reader (slice 2's behaviour) rebuild
        # as seen; CONTROL_PRS is empty until verify_pr runs (at start).
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        old = env.recorder(read=False)
        env.to_review(old, [_ctx(), _pr(12)])
        self.assertEqual(env.gh.calls, [])
        self.assertEqual(env.facts_file()['CONTROL_PRS'], '')
        new = env.recorder()
        new.drain_once()
        self.assertEqual(new.facts_of(TID)['prs_seen'], [('o/app', 12)])
        self.assertEqual(new.facts_of(TID)['prs_verified'], [])
        new.start_tickets([(TID, 4, env.obs([_ctx(), _pr(12)], whole=True),
                            'STEP_4_6')])
        new.drain_once()
        self.assertEqual(new.facts_of(TID)['prs_verified'], [('o/app', 12)])
        self.assertEqual(env.facts_file()['CONTROL_PRS'], 'o/app:12')

    def test_a_seen_note_never_dedupes_a_verified_one(self):
        index = f.FactsIndex()
        base = {'ticket': TID, 'fact': f.FACT_PRS,
                'value': {'repo': 'o/app', 'number': 3}, 'from': None,
                'generation': 4, 'position': 'STEP_4_5', 'epoch': 0,
                'intent': '1' * 32}
        for source in ('boundary', 'verified', 'baseline'):
            index.add({'kind': 'note', 'topic': f.TOPIC,
                       'ext': {**base, 'source': source}})
        facts = index.ticket(TID)
        self.assertEqual(facts.prs_seen, [('o/app', 3)])
        self.assertEqual(facts.prs_verified, [('o/app', 3)])
        only_seen = f.FactsIndex()
        only_seen.add({'kind': 'note', 'topic': f.TOPIC,
                       'ext': {**base, 'source': 'first-sight'}})
        self.assertEqual(only_seen.ticket(TID).prs_verified, [])
        self.assertEqual(f.render(only_seen.ticket(TID)).count(
            'CONTROL_PRS=\n'), 1)

    def test_unknown_head_is_seen_never_verified_and_not_read_again(self):
        # F17c (set membership): a worker's own STEP_4_5 bracket records a
        # pull request of another branch. Seen, not in CONTROL_PRS, one
        # `pr-check` note; no hold or pause in slice 4a.
        env = _PrEnv(self, _GitHub({('o/app', 66): _head('feat/evil')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(66)])
        facts = rec.facts_of(TID)
        self.assertEqual(facts['prs_seen'], [('o/app', 66)])
        self.assertEqual(facts['prs_verified'], [])
        self.assertEqual(facts['pr_settled'], {('o/app', 66): f.PR_UNKNOWN})
        self.assertEqual(env.facts_file()['CONTROL_PRS'], '')
        checks = env.notes_of(f.TOPIC_PR_CHECK)
        self.assertEqual([(c['code'], c['head']) for c in checks],
                         [(f.PR_UNKNOWN, 'feat/evil')])
        self.assertEqual(rec.health()['pr_unknown'], 1)
        rec.reaped(TID, 'PR_ITERATE', 5, env.obs(
            [_ctx(), _pr(66)], step='PR_ITERATE', bracket=[]))
        rec.drain_once()
        self.assertEqual(env.gh.calls, [('o/app', 66)])
        # A rebuild keeps it settled: still not read again.
        again = env.recorder()
        again.drain_once()
        again.start_tickets([(TID, 5, env.obs([_ctx(), _pr(66)],
                                              whole=True), 'STEP_4_6')])
        again.drain_once()
        self.assertEqual(env.gh.calls, [('o/app', 66)])
        self.assertEqual(again.facts_of(TID)['pr_settled'],
                         {('o/app', 66): f.PR_UNKNOWN})

    def test_the_integration_branch_as_head_stays_out(self):
        # F17f: no pause, no contradiction, not verified.
        env = _PrEnv(self, _GitHub({('o/app', 8): _head('epic/E-1')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(base='epic/E-1', integration='epic/E-1'),
                            _pr(8)])
        facts = rec.facts_of(TID)
        self.assertEqual(facts['prs_verified'], [])
        self.assertEqual(facts['pr_settled'], {('o/app', 8):
                                               f.PR_INTEGRATION})
        self.assertEqual(rec.health()['pr_unknown'], 0)
        self.assertEqual(env.notices, [])

    def test_reads_run_only_at_their_boundaries(self):
        # A STEP_4 reap reads nothing; the reaps of STEP_4_5, PR_ITERATE
        # and STEP_4_6 do.
        env = _PrEnv(self, _GitHub({('o/app', 1): None, ('o/app', 2): None,
                                    ('o/app', 3): None}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([_ctx()], whole=True))
        rec.drain_once()
        rec.reaped(TID, 'STEP_4', 2, env.obs([_ctx(), _pr(1)], step='STEP_4',
                                             bracket=[_pr(1)]))
        rec.drain_once()
        self.assertEqual(env.gh.calls, [])
        self.assertEqual(rec.facts_of(TID)['prs_seen'], [])
        for gen, step in ((3, 'STEP_4_6'), (4, 'PR_ITERATE')):
            env.clock.now += 1000
            rec.reaped(TID, step, gen, env.obs([_ctx(), _pr(1)], step=step,
                                               bracket=[]))
            rec.drain_once()
        self.assertEqual(env.gh.calls, [('o/app', 1)] * 2)


class BackOffAndCap(unittest.TestCase):

    def test_back_off_doubles_then_verifies(self):
        # F23c: two failed reads, then a good one: read at t, t+60,
        # t+60+120; nothing in between.
        env = _PrEnv(self, _GitHub({('o/app', 12): [
            None, None, _head('feat/TST-7-x')]}))
        rec = env.recorder()
        start = env.clock.now
        env.to_review(rec, [_ctx(), _pr(12)])
        self.assertEqual(len(env.gh.calls), 1)
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [])
        for now, reads in ((start + 59, 1), (start + 60, 2),
                           (start + 179, 2), (start + 180, 3)):
            env.clock.now = now
            rec.drain_once()
            self.assertEqual(len(env.gh.calls), reads, now - start)
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [('o/app', 12)])
        self.assertEqual(rec.health()['pr_unverified'], 2)
        self.assertEqual(env.facts_file()['CONTROL_PRS'], 'o/app:12')

    def test_the_back_off_stops_at_fifteen_minutes(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): None}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        delays = []
        for _ in range(8):
            key = next(iter(rec._backoff))
            next_at, delay = rec._backoff[key]
            delays.append(delay)
            env.clock.now = next_at
            rec.drain_once()
        self.assertEqual(delays, [60, 120, 240, 480, 900, 900, 900, 900])

    def test_at_most_four_reads_per_ticket_per_pass(self):
        log = [_ctx()] + [_pr(n) for n in range(1, 7)]
        env = _PrEnv(self, _GitHub({('o/app', n): _head('feat/TST-7-x')
                                    for n in range(1, 7)}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(log[:1], whole=True))
        rec.drain_once()
        rec.reaped(TID, 'STEP_4_5', 4, env.obs(log, step='STEP_4_5',
                                               bracket=log))
        rec.drain_once()
        self.assertEqual(len(env.gh.calls), 4)
        self.assertEqual(len(rec.facts_of(TID)['prs_verified']), 4)
        # The pairs the cap left over are read at the next pass.
        rec.drain_once()
        self.assertEqual(len(env.gh.calls), 6)
        self.assertEqual(len(rec.facts_of(TID)['prs_verified']), 6)
        rec.drain_once()
        self.assertEqual(len(env.gh.calls), 6)

    def test_no_branch_record_reads_nothing(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_pr(12)])
        self.assertEqual(env.gh.calls, [])
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [])
        # One count per boundary that found it (dispatch, reap), no read.
        self.assertEqual(rec.health()['pr_unverified'], 2)

    def test_a_terminal_drops_the_pending_reads(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): None}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        rec.terminal(TID, 4, 'done')
        rec.drain_once()
        env.clock.now += 10000
        rec.drain_once()
        self.assertEqual(len(env.gh.calls), 1)
        self.assertEqual(rec._backoff, {})


class BranchFact(unittest.TestCase):

    def test_the_first_record_stands_and_a_later_one_is_a_note(self):
        # F24: a later run used --branch. The first record stands, one
        # branch-changed note and one notice; a pull request of the new
        # branch is PR_BRANCH_CHANGED: seen, not verified, no pause.
        new = _ctx('feat/TST-7-y', 'release')
        env = _PrEnv(self, _GitHub({('o/app', 20): _head('feat/TST-7-y',
                                                         'release')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), new, _pr(20)])
        facts = rec.facts_of(TID)
        self.assertEqual(facts['branch'], BRANCH)
        self.assertEqual(facts['branch_changed'],
                         [{'ticket': 'feat/TST-7-y', 'base': 'release',
                           'integration': ''}])
        self.assertEqual(facts['pr_settled'], {('o/app', 20):
                                               f.PR_BRANCH_CHANGED})
        self.assertEqual(facts['prs_verified'], [])
        self.assertEqual(len(env.notes_of(f.TOPIC_BRANCH_CHANGED)), 1)
        notices = rec.take_notices()
        self.assertEqual(len(notices), 1)
        self.assertIn('Nothing is held', notices[0][1])
        # A second change: a note, no second notice.
        rec.reaped(TID, 'PR_ITERATE', 5, env.obs(
            [_ctx(), new, _ctx('feat/TST-7-z')], step='PR_ITERATE',
            bracket=[]))
        rec.drain_once()
        self.assertEqual(len(env.notes_of(f.TOPIC_BRANCH_CHANGED)), 2)
        self.assertEqual(rec.take_notices(), [])
        # A restart keeps the first record and the kept ones, and sends no
        # notice for the ticket again.
        again = env.recorder()
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['branch'], BRANCH)
        self.assertEqual(len(again.facts_of(TID)['branch_changed']), 2)
        again.start_tickets([(TID, 5, env.obs(
            [_ctx(), new, _ctx('feat/TST-7-w')], whole=True), 'STEP_4_6')])
        again.drain_once()
        self.assertEqual(again.take_notices(), [])

    def test_a_baseline_with_an_older_first_line(self):
        # F24c: the flag turned on mid-run; the first branch-context line is
        # older than the last. The fact takes the first, one
        # branch-changed note, a pull request matching the last is
        # PR_BRANCH_CHANGED, not PR_UNKNOWN.
        log = [_ctx(), _ctx('feat/TST-7-y', 'release'), _pr(20)]
        env = _PrEnv(self, _GitHub({('o/app', 20): _head('feat/TST-7-y',
                                                         'release')}))
        rec = env.recorder()
        rec.start_tickets([(TID, 4, env.obs(log, whole=True), 'STEP_4_6')])
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual(facts['branch'], BRANCH)
        self.assertEqual(len(env.notes_of(f.TOPIC_BRANCH_CHANGED)), 1)
        branch_notes = [n for n in env.notes_of()
                        if n['fact'] == f.FACT_BRANCH]
        self.assertEqual([n['source'] for n in branch_notes], ['baseline'])
        self.assertEqual(facts['pr_settled'], {('o/app', 20):
                                               f.PR_BRANCH_CHANGED})
        self.assertEqual(rec.health()['pr_unknown'], 0)

    def test_eight_changed_records_are_kept_the_ninth_counted(self):
        # F24e.
        changes = [_ctx(f'feat/TST-7-c{n}') for n in range(9)]
        env = _PrEnv(self, _GitHub({
            ('o/app', 30): _head('feat/TST-7-c7'),
            ('o/app', 31): _head('feat/TST-7-c8')}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([_ctx()], whole=True))
        rec.drain_once()
        for gen, change in enumerate(changes, start=2):
            rec.reaped(TID, 'STEP_4', gen, env.obs([_ctx(), change]))
            rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual(len(facts['branch_changed']), 8)
        self.assertEqual(facts['branch_changed_over'], 1)
        self.assertEqual(rec.health()['branch_changed_over'], 1)
        self.assertEqual(len(env.notes_of(f.TOPIC_BRANCH_CHANGED)), 8)
        log = [_ctx(), changes[-1], _pr(30), _pr(31)]
        rec.reaped(TID, 'STEP_4_5', 20, env.obs(log, step='STEP_4_5',
                                                bracket=log))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['pr_settled'],
                         {('o/app', 30): f.PR_BRANCH_CHANGED,
                          ('o/app', 31): f.PR_UNKNOWN})
        self.assertEqual(len(rec.take_notices()), 1)

    def test_a_later_epoch_takes_the_preamble_s_record(self):
        env = _PrEnv(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([_ctx()], whole=True))
        rec.drain_once()
        rec.terminal(TID, 3, 'done')
        rec.drain_once()
        later = {'ticket': 'feat/TST-7-again', 'base': 'develop',
                 'integration': ''}
        obs = f.gather([_ctx(), _ctx('feat/TST-7-again')],
                       f.read_notes(TID, str(env.repos)),
                       whole=True, preamble_branch=dict(later))
        rec.first_dispatch(TID, 4, obs)
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual((facts['epoch'], facts['branch']), (1, later))
        self.assertEqual(facts['branch_changed'], [])


class EpochAndState(unittest.TestCase):
    """Review fixes: an earlier epoch's merged pull request, the state
    recorded, the seen limit and the epoch roll's branch note."""

    def _done(self, rec, generation=3):
        rec.terminal(TID, generation, 'done')
        rec.drain_once()

    def test_an_epoch_1_merged_pr_is_not_verified_in_epoch_2(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): [
            _head('feat/TST-7-x'),
            _head('feat/TST-7-x', state='MERGED'),
            _head('feat/TST-7-x', state='MERGED')]}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [('o/app', 12)])
        verified = [n for n in env.notes_of()
                    if n.get('source') == f.SOURCE_VERIFIED]
        self.assertEqual([n['pr_state'] for n in verified], ['OPEN'])
        self._done(rec, 4)
        # Epoch 2: the same branch name, the old line still in the log.
        log = [_ctx(), _pr(12), _ctx()]
        rec.first_dispatch(TID, 5, env.obs(log, whole=True))
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual(facts['epoch'], 1)
        self.assertEqual(facts['prs_verified'], [])
        self.assertEqual(facts['pr_settled'], {('o/app', 12):
                                               f.PR_NOT_OPEN})
        self.assertEqual(env.facts_file()['CONTROL_PRS'], '')
        self.assertEqual(rec.health()['pr_not_open'], 1)
        # A bracket of this epoch records it: read again, and merged in
        # this epoch's own bracket verifies.
        rec.reaped(TID, 'STEP_4_5', 6, env.obs(log, step='STEP_4_5',
                                               bracket=[_pr(12)]))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [('o/app', 12)])
        self.assertEqual(len(env.gh.calls), 3)
        # A rebuild agrees.
        again = env.recorder(read=False)
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['prs_verified'],
                         [('o/app', 12)])
        self.assertEqual(again.facts_of(TID)['pr_settled'], {})

    def test_a_fork_pr_stays_out(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x',
                                                         cross=True)}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(), _pr(12)])
        facts = rec.facts_of(TID)
        self.assertEqual(facts['prs_verified'], [])
        self.assertEqual(facts['pr_settled'], {('o/app', 12): f.PR_UNKNOWN})

    def test_no_base_and_no_integration_is_no_record(self):
        env = _PrEnv(self, _GitHub({('o/app', 12): _head('feat/TST-7-x')}))
        rec = env.recorder()
        env.to_review(rec, [_ctx(base='', integration=''), _pr(12)])
        facts = rec.facts_of(TID)
        self.assertIsNone(facts['branch'])
        self.assertEqual(env.gh.calls, [])
        self.assertEqual(facts['pr_settled'], {})
        self.assertEqual(rec.health()['pr_unknown'], 0)

    def test_pair_65_from_a_bracket_is_still_seen(self):
        flood = [_ctx()] + [_pr(n, 'o/flood') for n in range(1, 71)]
        env = _PrEnv(self, _GitHub({('o/app', 999): _head('feat/TST-7-x')}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(flood, whole=True))
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual(len(facts['prs_seen']), f.PR_SEEN_LIMIT)
        self.assertEqual(rec.health()['pr_seen_over'], 6)
        notices = rec.take_notices()
        self.assertEqual(len(notices), 1)
        self.assertIn('more than 64', notices[0][1])
        self.assertEqual(sum('more than 64' in line for line in env.lines),
                         1)
        # The same flood again: counted once per distinct pair, no second
        # notice.
        rec.reaped(TID, 'STEP_4_6', 3, env.obs(flood, step='STEP_4_6',
                                               bracket=[]))
        rec.drain_once()
        self.assertEqual(rec.health()['pr_seen_over'], 6)
        self.assertEqual(rec.take_notices(), [])
        # The ticket's own pull request, in its bracket, is still taken.
        log = flood + [_pr(999)]
        rec.reaped(TID, 'STEP_4_5', 4, env.obs(log, step='STEP_4_5',
                                               bracket=[_pr(999)]))
        for _ in range(20):
            rec.drain_once()
        self.assertIn(('o/app', 999), rec.facts_of(TID)['prs_verified'])

    def test_epoch_roll_to_another_branch_always_tells(self):
        env = _PrEnv(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([_ctx()], whole=True))
        rec.drain_once()
        rec.reaped(TID, 'STEP_4', 2, env.obs([_ctx(), _ctx('feat/TST-7-y')]))
        rec.drain_once()
        self.assertEqual(len(rec.take_notices()), 1)   # the one per ticket
        self._done(rec)
        later = {'ticket': 'feat/TST-7-again', 'base': 'develop',
                 'integration': ''}
        obs = f.gather([_ctx('feat/TST-7-again')],
                       f.read_notes(TID, str(env.repos)), whole=True,
                       preamble_branch=dict(later))
        rec.first_dispatch(TID, 4, obs)
        rec.drain_once()
        roll = [n for n in env.notes_of(f.TOPIC_BRANCH_CHANGED)
                if 'previous' in n]
        self.assertEqual(len(roll), 1)
        self.assertEqual((roll[0]['epoch'], roll[0]['record'],
                          roll[0]['previous']), (1, later, BRANCH))
        notices = rec.take_notices()
        self.assertEqual(len(notices), 1)
        self.assertIn('runs again on another branch', notices[0][1])
        self.assertEqual(rec.facts_of(TID)['branch'], later)
        # The same branch again in a third epoch: no note, no notice.
        self._done(rec, 5)
        rec.first_dispatch(TID, 6, obs)
        rec.drain_once()
        self.assertEqual(len([n for n in env.notes_of(
            f.TOPIC_BRANCH_CHANGED) if 'previous' in n]), 1)
        self.assertEqual(rec.take_notices(), [])


class ReadBudget(unittest.TestCase):
    """Review fixes: the hourly read budget, the back-off pair cap, and
    reads that run after the appends within a time budget."""

    def _flood(self, count, answer=None):
        log = [_ctx()] + [_pr(n) for n in range(1, count + 1)]
        env = _PrEnv(self, _GitHub({('o/app', n): answer
                                    for n in range(1, count + 1)}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(log[:1], whole=True))
        rec.drain_once()
        rec.reaped(TID, 'STEP_4_5', 4, env.obs(log, step='STEP_4_5',
                                               bracket=log))
        return env, rec, log

    def test_hourly_budget_and_back_off_pair_cap(self):
        env, rec, log = self._flood(20)
        for _ in range(10):
            rec.drain_once()
        self.assertEqual(len(env.gh.calls), f.PR_READS_PER_HOUR)
        health = rec.health()
        self.assertEqual(health['pr_budget_spent'], 1)
        self.assertEqual(len(rec._backoff), f.PR_BACKOFF_PAIRS)
        self.assertEqual(health['pr_backoff_over'],
                         f.PR_READS_PER_HOUR - f.PR_BACKOFF_PAIRS)
        # A dispatch that brings nothing new reads nothing more.
        rec.first_dispatch(TID, 5, env.obs(log, whole=True))
        rec.drain_once()
        self.assertEqual(len(env.gh.calls), f.PR_READS_PER_HOUR)
        # A pair new at a boundary is read there even with the budget
        # spent.
        rec.reaped(TID, 'STEP_4_5', 6, env.obs(
            log + [_pr(99)], step='STEP_4_5', bracket=[_pr(99)]))
        rec.drain_once()
        self.assertEqual(env.gh.calls[-1], ('o/app', 99))
        self.assertEqual(len(env.gh.calls), f.PR_READS_PER_HOUR + 1)
        # An hour later the budget is back.
        env.clock.now += 3601
        rec.drain_once()
        self.assertGreater(len(env.gh.calls), f.PR_READS_PER_HOUR + 1)

    def test_planted_pairs_stay_within_the_hourly_budget(self):
        # 72 planted, never-settling pairs (reads fail), re-presented at
        # many dispatches and VERIFY reaps within one hour: beyond the
        # one read each pair may get when it is new (seen, then bracket),
        # every read counts against PR_READS_PER_HOUR.
        planted = [_pr(n, 'o/planted') for n in range(1, 73)]
        log = [_ctx()] + planted
        env = _PrEnv(self, _GitHub())
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(log, whole=True))
        rec.drain_once()
        new_reads = len(env.gh.calls)
        gen = 2
        for _ in range(30):
            env.clock.now += 60
            rec.first_dispatch(TID, gen, env.obs(log, whole=True))
            rec.drain_once()
            rec.reaped(TID, 'STEP_4_6', gen + 1, env.obs(
                log, step='STEP_4_6', bracket=[]))
            rec.drain_once()
            gen += 2
        # The first dispatch read at most the per-pass cap as new pairs;
        # everything after is within the hourly budget.
        self.assertLessEqual(new_reads, f.PR_READS_PER_CYCLE)
        self.assertLessEqual(len(env.gh.calls),
                             new_reads + f.PR_READS_PER_HOUR)

    def test_a_not_open_read_planned_before_a_bracket_is_dropped(self):
        # Same pass: a dispatch plans a read of a candidate (not a bracket
        # pair), then a STEP_4_5 reap records the pair in its bracket. The
        # read says MERGED: not settled as PR_NOT_OPEN (the pair is a
        # bracket pair by now), and read again; memory and a rebuild agree.
        env = _PrEnv(self, _GitHub({('o/app', 12): [
            _head('feat/TST-7-x', state='MERGED'),
            _head('feat/TST-7-x', state='MERGED')]}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([_ctx()], whole=True))
        rec.drain_once()
        log = [_ctx(), _pr(12)]
        rec.first_dispatch(TID, 2, env.obs(log))
        rec.reaped(TID, 'STEP_4_5', 3, env.obs(log, step='STEP_4_5',
                                               bracket=[_pr(12)]))
        rec.drain_once()
        self.assertEqual(len(env.gh.calls), 1)
        self.assertEqual(rec.facts_of(TID)['pr_settled'], {})
        self.assertEqual(env.notes_of(f.TOPIC_PR_CHECK), [])
        rebuilt = env.recorder(read=False)
        rebuilt.drain_once()
        self.assertEqual(rebuilt.facts_of(TID)['pr_settled'], {})
        # The next pass reads it again, as a bracket pair: verified.
        rec.drain_once()
        self.assertEqual(len(env.gh.calls), 2)
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [('o/app', 12)])

    def test_reads_run_after_the_appends_within_the_pass_budget(self):
        mono = [0.0]
        timeouts = []
        env = _PrEnv(self)
        appended_before = []

        def slow(repo, number, timeout):
            timeouts.append(timeout)
            # The seen notes of this pass are in the ledger already.
            appended_before.append(sum(
                1 for n in env.notes_of() if n['fact'] == f.FACT_PRS))
            mono[0] += 20
            return None
        env.gh = slow
        log = [_ctx()] + [_pr(n) for n in range(1, 4)]
        rec = env.recorder()
        rec._monotonic = lambda: mono[0]
        rec.first_dispatch(TID, 1, env.obs(log[:1], whole=True))
        rec.drain_once()
        rec.reaped(TID, 'STEP_4_5', 4, env.obs(log, step='STEP_4_5',
                                               bracket=log))
        rec.drain_once()
        # 30 s for the pass: the first read gets 30, the second the 10
        # left, the third waits for the next pass.
        self.assertEqual(timeouts, [30, 10])
        self.assertEqual(appended_before, [3, 3])
        self.assertEqual(rec.health()['pr_reads_deferred'], 1)
        rec.drain_once()
        self.assertEqual(len(timeouts), 3)

    def test_stop_reads_nothing_more(self):
        env, rec, _log = self._flood(3, _head('feat/TST-7-x'))
        rec._stop.set()
        rec.drain_once()
        self.assertEqual(env.gh.calls, [])
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [])


class Supervisor(unittest.TestCase):
    """The real Supervisor: with the setting on, the reap of STEP_4_5 reads
    the pull request through the `pr-verify` helper row; with it off, no
    such read and no ledger."""

    def _run(self, flag):
        from fleetd.tests import _cycle_trace as ct
        from fleetd.tests.test_facts_supervisor import FactsHarness, _run
        real = helper.run_helper
        reads = []

        def run_helper(helper_id, argv, **options):
            if helper_id == 'pr-verify':
                reads.append(argv)
                return subprocess.CompletedProcess(argv, 0, json.dumps({
                    'headRefName': 'feat/TST-1-x', 'baseRefName': 'develop',
                    'state': 'OPEN', 'isCrossRepository': False}), '')
            return real(helper_id, argv, **options)

        complexity, script = ct.scenarios()['auto-simple']
        ctx = ('META|branch-context|info|base=develop;integration=;'
               'source=default;ticket=feat/TST-1-x;uat-policy=;merge-policy=')
        pr = 'META|pr-created|info|{"pr":12,"repo":"o/app"}'
        steps = []
        for label, op in script:
            if label == 'seed':
                steps.append((label, lambda h, op=op: (op(h), h.add(ctx))))
            elif label == 'verify reaped':
                steps.append((label, ct._w((ct.VERIFY[0], pr), 'PASS')))
            else:
                steps.append((label, op))
        with mock.patch.object(helper, 'run_helper', run_helper):
            with FactsHarness(complexity, flag=flag,
                              real_pr_read=True) as h:
                _run(h, steps[:7])
                state = (h.rec.facts_of(ct.TID) if h.rec is not None
                         else None)
                ledger = Path(h.state_dir).glob('**/control-ledger*')
                return reads, state, list(ledger)

    def test_flag_on_verifies_at_the_reap(self):
        reads, state, _ledger = self._run(True)
        self.assertEqual(reads, [['gh', 'pr', 'view', '12', '--repo=o/app',
                                  '--json',
                                  'headRefName,baseRefName,state,'
                                  'isCrossRepository,headRefOid']])
        self.assertEqual(state['prs_verified'], [('o/app', 12)])
        self.assertEqual(state['branch']['ticket'], 'feat/TST-1-x')

    def test_the_harness_never_reaches_gh(self):
        from fleetd.tests import _cycle_trace as ct
        from fleetd.tests.test_facts_supervisor import FactsHarness
        complexity, _script = ct.scenarios()['auto-simple']
        with mock.patch.object(helper, 'run_helper') as run:
            with FactsHarness(complexity) as h:
                self.assertIsNone(h.rec._pr_read('o/app', 1, 30))
                self.assertEqual(h.pr_reads, [('o/app', 1)])
        run.assert_not_called()

    def test_flag_off_reads_nothing(self):
        saved = os.environ.pop('FLEET_CONTROL_FACTS', None)
        try:
            reads, state, ledger = self._run(False)
        finally:
            if saved is not None:
                os.environ['FLEET_CONTROL_FACTS'] = saved
        self.assertEqual((reads, state, ledger), ([], None, []))


if __name__ == '__main__':
    unittest.main()
