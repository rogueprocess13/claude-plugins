"""After a PR review, through the supervisor (phase-dispatch-complete,
slices 5 to 7): the auto-merge, the feedback check, the terminal lines fleetd
writes, and where all of it runs.

The pipeline's own scripts run for real (`phase-route.sh`, `autonomy.sh`,
`manifest-read.sh`, `spawn-helper.sh`, `router-step.sh pr-feedback-check`);
only `gh` is a stub on `PATH`, which answers from one JSON file and records
its calls. No worker is forked and nothing leaves the machine.

The merge-rule table (`lib/tests/fixtures/merge-rule/table.tsv`) is asked of
the reap path here, row by row. `test_orchestration.py` asks it of
`run_auto_merge` and `lib/tests/test-pr-merge-gate.sh` of the two bash copies.

Kept out of `test_supervisor.py`, which is not to grow.
"""

import json
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import post_dispatch  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import _merge_rule  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
              / 'dispatch-table.json')
TID = 'TEST-7'

_GH = '''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "@CALLS@"
if [ -n "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]; then echo github >> "@SEEN@"; fi
if [ -n "${LINEAR_API_KEY:-}" ]; then echo tracker >> "@SEEN@"; fi
filter=""
prev=""
for a in "$@"; do
  [ "$prev" != --jq ] || filter="$a"
  prev="$a"
done
case "$1 $2" in
"auth status") exit 0 ;;
"api user") echo pipeline-bot; exit 0 ;;
"pr view")
  [ ! -e "@FAIL@" ] || exit 1
  if [ -n "$filter" ]; then jq -r "$filter" "@PR@"; else cat "@PR@"; fi
  exit 0
  ;;
"pr merge") [ ! -e "@MERGE_FAIL@" ] || exit 1; exit 0 ;;
esac
exit 0
'''

HUMAN = [
    {'createdAt': '2026-10-01T09:00:00Z', 'author': {'login': 'pipeline-bot'},
     'authorAssociation': 'MEMBER', 'body': 'review'},
    {'createdAt': '2026-10-01T11:00:00Z', 'author': {'login': 'a-person'},
     'authorAssociation': 'COLLABORATOR', 'body': 'please rename'},
]


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Base(unittest.TestCase):
    """A supervisor over a scratch tickets root, the real pipeline lib and a
    stub `gh`."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = Path(self._tmp.name).resolve()
        self.root = root
        self.state_dir = root / 'state'
        self.tickets = root / 'tickets'
        (self.tickets / 'logs').mkdir(parents=True)
        self.state_dir.mkdir()
        self.log_file = self.tickets / 'logs' / f'{TID}-pipeline.log'
        self.log_file.write_text('')
        self.env_file = root / 'env.sh'
        self.calls = root / 'gh.calls'
        self.seen = root / 'gh.seen'
        self.pr_json = root / 'pr.json'
        self.calls.write_text('')
        self.seen.write_text('')
        self._pr()
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        gh = bin_dir / 'gh'
        gh.write_text(_GH.replace('@CALLS@', str(self.calls))
                      .replace('@SEEN@', str(self.seen))
                      .replace('@PR@', str(self.pr_json))
                      .replace('@FAIL@', str(root / 'view.fail'))
                      .replace('@MERGE_FAIL@', str(root / 'merge.fail')))
        gh.chmod(0o755)
        env = mock.patch.dict(os.environ, {
            router_step.FLAG: 'true',
            'FLEET_DISPATCH_TABLE': str(TABLE_PATH),
            'PATH': f'{bin_dir}:{os.environ.get("PATH", "")}',
            'REPOS_ROOT': str(self.tickets),
            'GITHUB_PERSONAL_ACCESS_TOKEN': 'not-a-real-token',
            'LINEAR_API_KEY': 'not-a-real-key',
            'TICKET_TMP_DIR': str(root / 'scratch'),
        })
        env.start()
        self.addCleanup(env.stop)
        (root / 'scratch').mkdir(mode=0o700)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'))
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)

    # ── fixtures ────────────────────────────────────────────────────────────

    def _pr(self, state='OPEN', comments=(), head='feat'):
        self.pr_json.write_text(json.dumps(
            {'headRefName': head, 'state': state,
             'comments': list(comments)}))

    def _ticket(self, score='simple', requested='auto', logmode='auto',
                outcome='Smooth', case=''):
        """One merge-rule row as a ticket on disk: notes, env file, log."""
        if score in ('simple', 'complex'):
            notes = self.tickets / f'{TID}--fix-thing'
            notes.mkdir(exist_ok=True)
            (notes / 'notes.md').write_text(
                f'# Notes\n\n## Complexity\n**Score:** {score}\n'
                f'**Weighted:** 3\n')
        lines = [f'export REPOS_ROOT="{self.tickets}"',
                 'export MERGE_POLICY=""', 'export INTEGRATION_BRANCH=""']
        if requested:
            lines.append(f'export AUTONOMY="{requested}"')
        self.env_file.write_text('\n'.join(lines) + '\n')
        self.log_file.write_text('\n'.join(_merge_rule.log_lines(
            logmode, outcome, case, review=False)) + '\n')
        self._pr(state='MERGED' if case == 'already-merged' else 'OPEN')

    def _entry(self, step_id):
        return {'phase': 'PR-REVIEW', 'step_id': step_id,
                'log_file': str(self.log_file), 'hb_log_file': '',
                'env_file': str(self.env_file), 'reason': 'dispatched',
                'log_line_offset': 0, 'generation': 1}

    def _log(self):
        return self.log_file.read_text()

    def _gh_calls(self, prefix=''):
        return [line for line in self.calls.read_text().splitlines()
                if line.startswith(prefix)]

    def _reap(self, step_id='STEP_4_6', verdict='PASS', exit_code=0,
              drain=True):
        """Reap one PR-REVIEW worker whose post-spawn recorded `verdict`.
        Returns `(spawned step ids, finalize mock)`."""
        def _post_spawn(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write('2026-10-01T00:00:02Z|META|phase-route-anchor|info|'
                         'PR-REVIEW attempt=1\n')
                if verdict:
                    fh.write(
                        '2026-10-01T00:00:02Z|META|phase-result|info|'
                        + json.dumps({'phase': phase_arg,
                                      'claimed_verdict': verdict,
                                      'parse_status': 'ok'},
                                     separators=(',', ':')) + '\n')
            return router_step.PostSpawn(True, '', '')

        skip = router_step.Inspector(True, 'skip', '', '')
        no_retro = router_step.RetroCheck(False, (), False, True, '')
        spawned = []
        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=skip), \
                mock.patch.object(router_step, 'retro_check',
                                  return_value=no_retro), \
                mock.patch.object(
                    self.sup, 'spawn_phase',
                    side_effect=lambda tid, step, *a, **k:
                    spawned.append(step)), \
                mock.patch.object(
                    self.sup, 'spawn_pr_iterate',
                    side_effect=lambda *a, **k:
                    spawned.append(phase_mod.PR_ITERATE)), \
                mock.patch.object(sup_mod, '_notify_gate_stop',
                                  lambda *a, **kw: None), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal',
                                  return_value=[]) as finalize:
            self.sup._advance_phase_dispatch_locked(
                TID, self._entry(step_id), exit_code, 'exit')
            if drain:
                self.sup._drain_offlock()
        return spawned, finalize


# ── slice 5: the merge-rule table, through the reap path ────────────────────

class _NoFacts:
    """A flag-on recorder before its first ledger read (control-recorded-
    facts slice 5): no facts, no pull request in the control set."""

    def merge_facts(self, tid):
        return None

    def verify_for_use(self, *args, **kwargs):
        return 'PR_UNVERIFIED', None


class MergeRuleTableTest(_Base):

    VERDICT = {'review-warn': 'WARN', 'review-unparsed': ''}

    def test_the_reap_path_answers_every_row_as_the_table_says(self):
        rows = _merge_rule.rows()
        self.assertGreaterEqual(len(rows), 30)
        for score, req, logmode, outcome, want, case in rows:
            with self.subTest(score=score, requested=req, log=logmode,
                              outcome=outcome, case=case):
                for path in self.tickets.glob(f'{TID}--*/notes.md'):
                    path.unlink()
                post_dispatch.close(str(self.state_dir), TID)
                self.calls.write_text('')
                self._ticket(score, req, logmode, outcome, case)
                if case == 'ledger-absent':
                    # FLEET_CONTROL_FACTS on and the ledger not read yet:
                    # the merge's ctx carries a recorder that knows nothing.
                    real_ctx = self.sup._post_dispatch_ctx

                    def _ctx(tid, record, real_ctx=real_ctx):
                        ctx = real_ctx(tid, record)
                        ctx['control_facts'] = _NoFacts()
                        return ctx
                    with mock.patch.object(self.sup, '_post_dispatch_ctx',
                                           side_effect=_ctx):
                        self._reap(verdict='PASS')
                    log = self._log()
                    self.assertEqual(self._gh_calls('pr merge'), [], log)
                    self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: ',
                                  log)
                    # Nor is the pull request read as merged or commented.
                    self.assertIn('|META|pr-feedback-check|warn|'
                                  'PR_UNVERIFIED: ', log)
                    continue
                self._reap(verdict=self.VERDICT.get(case, 'PASS'))
                merges = self._gh_calls('pr merge')
                log = self._log()
                self.assertEqual(bool(merges), want == 'yes', log)
                self.assertEqual(
                    '|META|auto-merge|info|observed: merged by worker' in log,
                    want == 'observed', log)
                self.assertEqual('|META|pr-auto-merge|done|12' in log,
                                 want == 'yes', log)
                if want == 'no' and case not in self.VERDICT:
                    # The review passed and the merge did not happen: the
                    # log says why.
                    self.assertIn('|META|pr-auto-merge|skip|', log)
                if case in self.VERDICT:
                    # A review that did not pass never reaches the merge.
                    self.assertNotIn('pr-auto-merge', log)
                    self.assertEqual(self._gh_calls(), [])
                if case in _merge_rule.REPO_UNKNOWN:
                    self.assertIn('|META|pr-auto-merge|skip|'
                                  'MERGE_INPUT_MISSING: repo, ', log)
                    # Nor does the feedback check ask GitHub about it.
                    self.assertEqual(self._gh_calls('pr '), [])
                    self.assertIn('|META|pr-feedback-check|warn|', log)
                if case in ('multi-repo', 'multi-repo-older'):
                    self.assertEqual(
                        merges, ['pr merge 12 --repo acme/web --squash '
                                 '--auto'])
                    self.assertIn('pr view 12 --repo acme/web --json '
                                  'headRefName,state', self._gh_calls())

    def test_a_missing_input_names_the_input(self):
        cases = (('no-pr', {}, 'MERGE_INPUT_MISSING: PR number'),
                 ('no-branch', {}, 'PR_BRANCH_UNRECORDED'),
                 ('', {'outcome': ''}, 'MERGE_INPUT_MISSING: outcome label'),
                 ('', {'requested': ''}, 'MERGE_INPUT_MISSING: autonomy'))
        for case, over, text in cases:
            with self.subTest(case=case, over=over):
                post_dispatch.close(str(self.state_dir), TID)
                self._ticket(case=case, **over)
                self._reap()
                self.assertIn(f'|META|pr-auto-merge|skip|{text}', self._log())
                self.assertEqual(self._gh_calls('pr merge'), [])

    def test_a_failed_merge_warns_and_the_ticket_goes_on(self):
        self._ticket()
        (self.root / 'merge.fail').write_text('')
        _spawned, finalize = self._reap()
        self.assertIn('|META|pr-auto-merge|warn|gh pr merge 12 failed',
                      self._log())
        self.assertNotIn('|META|pr-auto-merge|done|', self._log())
        self.assertNotIn('gate-stop', self._log())

    def test_a_head_that_cannot_be_read_never_merges(self):
        self._ticket()
        (self.root / 'view.fail').write_text('')
        self._reap()
        self.assertIn('|META|pr-auto-merge|skip|PR_HEAD_UNREADABLE',
                      self._log())
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_a_head_that_is_another_branch_never_merges(self):
        self._ticket()
        self._pr(head='someone-elses-branch')
        self._reap()
        self.assertIn('|META|pr-auto-merge|skip|PR_HEAD_MISMATCH',
                      self._log())
        self.assertEqual(self._gh_calls('pr merge'), [])


class DecideMergeTest(unittest.TestCase):
    """`decide_merge` is pure: the same inputs, the same answer, no I/O."""

    def _inputs(self, **over):
        base = dict(
            tid=TID, log_file='/nowhere/x-pipeline.log', requested='auto',
            mode='auto', merge_policy='', integration_branch='',
            complexity='simple', complex_allowed=False, outcome='Smooth',
            review_terminal='done|OK — fine', route_verdict='OK',
            route_source='phase-result', pr_raw='12', ticket_branch='feat',
            repo='', live=None, sources={})
        base.update(over)
        return orchestration.MergeInputs(**base)

    def _live(self, head='feat', state='OPEN'):
        return {'head': head, 'state': state}

    def test_it_asks_for_the_live_pull_request_only_when_all_else_holds(self):
        self.assertEqual(orchestration.decide_merge(self._inputs()).action,
                         orchestration.MERGE_LIVE)
        self.assertEqual(
            orchestration.decide_merge(self._inputs(outcome='Rough')).action,
            orchestration.MERGE_SKIP)

    def test_the_answers(self):
        cases = (
            ({'live': self._live()}, 'merge', ''),
            ({'live': self._live(state='MERGED')}, 'observed', ''),
            ({'live': self._live(state='CLOSED')}, 'skip', 'PR_CLOSED'),
            ({'live': self._live(head='other')}, 'skip', 'PR_HEAD_MISMATCH'),
            ({'live': {}}, 'skip', 'PR_HEAD_UNREADABLE'),
            ({'live': self._live(), 'integration_branch': 'feat'}, 'skip',
             'INTEGRATION_PR_GUARD'),
            ({'requested': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'mode': 'manual'}, 'skip', 'NOT_ELIGIBLE'),
            ({'merge_policy': 'manual'}, 'skip', 'MERGE_AUTHORIZATION'),
            ({'complexity': 'complex'}, 'skip', 'NOT_ELIGIBLE'),
            ({'complexity': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'outcome': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'review_terminal': 'done|WARN — x'}, 'skip', 'PR_REVIEW_NOT_OK'),
            ({'route_verdict': 'BLOCK'}, 'skip', 'PR_REVIEW_NOT_OK'),
            ({'pr_raw': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'pr_raw': '#12'}, 'skip', 'PR_NUMBER_INVALID'),
            ({'ticket_branch': ''}, 'skip', 'PR_BRANCH_UNRECORDED'),
        )
        for over, action, code in cases:
            with self.subTest(over=over):
                decision = orchestration.decide_merge(self._inputs(**over))
                self.assertEqual((decision.action, decision.code),
                                 (action, code), decision)

    def test_a_complex_ticket_merges_only_when_allowed(self):
        decision = orchestration.decide_merge(self._inputs(
            complexity='complex', complex_allowed=True, live=self._live()))
        self.assertEqual(decision.action, orchestration.MERGE)

    def test_it_reads_nothing(self):
        with mock.patch('builtins.open', side_effect=AssertionError), \
                mock.patch('subprocess.run', side_effect=AssertionError):
            orchestration.decide_merge(self._inputs(live=self._live()))


# ── slice 6: the feedback check decides where a passed review goes ──────────

class FeedbackRouteTest(_Base):

    def test_a_merged_pull_request_ends_the_ticket(self):
        self._ticket(case='already-merged')
        spawned, finalize = self._reap()
        self.assertEqual(spawned, [])
        finalize.assert_called_once()

    def test_a_human_comment_spawns_the_reconcile_agent(self):
        self._ticket(requested='manual', logmode='manual')
        self._pr(comments=HUMAN)
        spawned, finalize = self._reap()
        self.assertEqual(spawned, ['STEP_5_5'])
        finalize.assert_not_called()

    def test_the_check_runs_after_the_merge(self):
        self._ticket()
        self._reap()
        calls = self._gh_calls()
        merge = calls.index('pr merge 12 --squash --auto')
        states = [i for i, line in enumerate(calls)
                  if line.startswith('pr view 12 --json state')]
        self.assertTrue(states and min(states) > merge, calls)

    def test_no_comment_goes_on_to_document(self):
        self._ticket(requested='manual', logmode='manual')
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        decision = act.call_args[0][1]
        self.assertEqual((decision.kind, decision.step_id),
                         (phase_mod.NEXT_ADVANCE, 'STEP_5'))

    def test_a_failed_gh_call_warns_and_goes_on_to_document(self):
        self._ticket(requested='manual', logmode='manual')
        (self.root / 'view.fail').write_text('')
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        self.assertEqual(act.call_args[0][1].step_id, 'STEP_5')
        self.assertIn('|META|pr-feedback-check|warn|gh pr view failed',
                      self._log())

    def test_a_missing_script_entry_is_the_gate_stop(self):
        self._ticket(requested='manual', logmode='manual')
        unavailable = orchestration.StepResult(
            'pr_feedback_check', orchestration.UNAVAILABLE,
            'router-step.sh has no pr-feedback-check', True, None)
        with mock.patch.object(orchestration, 'run_pr_feedback_check',
                               return_value=unavailable), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        decision = act.call_args[0][1]
        self.assertEqual(decision.kind, phase_mod.NEXT_TERMINAL)
        self.assertEqual(decision.gate_stop_code,
                         orchestration.GATE_STOP_ROUTER_STEP_UNAVAILABLE)

    def test_the_reconcile_loop_stops_at_its_cap(self):
        self._ticket(requested='manual', logmode='manual')
        self._pr(comments=HUMAN)
        spawned, _fin = self._reap()
        self.assertEqual(spawned, ['STEP_5_5'])
        cap = self.table.loop('STEP_5_5')['max_iterations']
        for cycle in range(1, cap + 1):
            spawned, finalize = self._reap(step_id='STEP_5_5')
            self.assertIn(f'|PR-REVIEW|pr-reconcile|done|cycle#{cycle} '
                          f'reconciled', self._log())
            if cycle < cap:
                self.assertEqual(spawned, ['STEP_5_5'], cycle)
            else:
                # The person is still commenting: the cap ends it.
                self.assertEqual(spawned, [])
                finalize.assert_called_once()
                self.assertIn('PR_FEEDBACK_EXHAUSTED',
                              repr(finalize.call_args))

    def test_a_reconcile_agent_that_crashed_ends_the_ticket(self):
        self._ticket(requested='manual', logmode='manual')
        self._pr(comments=HUMAN)
        spawned, finalize = self._reap(step_id='STEP_5_5', verdict='',
                                       exit_code=1)
        self.assertEqual(spawned, [])
        finalize.assert_called_once()
        self.assertNotIn('reconciled', self._log())

    def test_next_step_only_routes_on_the_answer_it_is_given(self):
        done = phase_mod.PhaseOutcome('done', 'OK', 'phase-result', '')
        for answer, step in (('STEP_6', 'STEP_6'), ('STEP_5_5', 'STEP_5_5'),
                             ('STEP_5', 'STEP_5'), ('', 'STEP_5'),
                             ('STEP_9', 'STEP_5')):
            with mock.patch('subprocess.run', side_effect=AssertionError):
                decision = phase_mod.next_step(
                    self.table, 'STEP_4_6', done, {}, pr_feedback=answer)
            self.assertEqual(decision.step_id, step, answer)


# ── the terminal lines fleetd writes ────────────────────────────────────────

class ReviewTerminalTest(_Base):

    def test_a_passed_review_writes_the_ok_terminal(self):
        self._ticket(requested='manual', logmode='manual')
        self._reap()
        self.assertRegex(self._log(),
                         r'(?m)^[^|]+\|PR-REVIEW\|pr-review\|done\|OK — ')

    def test_the_iterate_loop_stops_at_its_cap(self):
        self._ticket(requested='manual', logmode='manual')
        cap = self.table.loop('STEP_4_6')['max_iterations']
        seen = []
        for _round in range(cap + 1):
            spawned, finalize = self._reap(verdict='WARN')
            seen.append((spawned, finalize.called))
            if finalize.called:
                break
        self.assertTrue(seen[-1][1], seen)
        self.assertLessEqual(len(seen), cap)
        self.assertEqual(self._log().count('|PR-REVIEW|pr-review|done|WARN'),
                         len(seen))
        for spawned, _called in seen[:-1]:
            self.assertEqual(spawned, [phase_mod.PR_ITERATE])

    def test_a_terminal_that_cannot_be_written_only_warns(self):
        self._ticket()
        with mock.patch.object(
                phase_mod, 'phase_terminal_write',
                side_effect=phase_mod.TerminalWriteError('no helper')):
            self._reap()
        log = self._log()
        self.assertIn('|META|review-terminal|warn|STEP_4_6', log)
        # With no terminal the merge is refused, visibly.
        self.assertIn('|META|pr-auto-merge|skip|PR_REVIEW_NOT_OK', log)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_the_outcome_of_each_step(self):
        ok = phase_mod.PhaseOutcome('done', 'OK', 'phase-result', 'claimed')
        none = phase_mod.PhaseOutcome('fail', '', 'exit-code', 'no verdict')
        stop = phase_mod.PhaseOutcome('fail', '', 'gate-stop', 'X')
        fn = phase_mod.review_terminal_outcome
        self.assertEqual(fn('STEP_4_6', ok, 0, {}), (ok, ok))
        self.assertEqual(fn('STEP_4_6', none, 0, {}), (none, none))
        result, outcome = fn('STEP_5_5', none, 0, {'PR_FEEDBACK_CYCLE': 1})
        self.assertEqual((result.result, outcome.detail, outcome.verdict),
                         ('done', 'cycle#2 reconciled', ''))
        self.assertEqual(fn('STEP_5_5', none, 1, {})[0].result, 'fail')
        self.assertEqual(fn('STEP_5_5', stop, 0, {})[0].result, 'fail')


# ── design D12: nothing that talks to the network runs under the lock ───────

class OffLockTest(_Base):

    def _lock_is_free(self):
        """Can another thread take the supervisor's lock right now?"""
        got = []

        def _try():
            ok = self.sup._state_lock.acquire(timeout=2)
            got.append(ok)
            if ok:
                self.sup._state_lock.release()

        thread = threading.Thread(target=_try)
        thread.start()
        thread.join(5)
        return got == [True]

    def _watched(self, kind, result_detail=''):
        free = []

        def _runner(item, ctx, *a, **kw):
            free.append(self._lock_is_free())
            return orchestration.StepResult(
                kind, orchestration.OK, result_detail, False, 0)
        return free, _runner

    def test_the_merge_and_the_check_run_with_the_lock_released(self):
        self._ticket()
        merge_free, merge = self._watched('auto_merge')
        check_free, check = self._watched('pr_feedback_check', 'STEP_5')
        with mock.patch.object(orchestration, 'run_auto_merge', merge), \
                mock.patch.object(orchestration, 'run_pr_feedback_check',
                                  check), \
                mock.patch.object(self.sup, '_act_on_next_step_locked'):
            with self.sup._state_lock:
                self._reap(drain=False)
                # Under the lock nothing ran; the ticket is marked busy.
                self.assertEqual((merge_free, check_free), ([], []))
                self.assertIn(TID, self.sup._offlock_busy)
            self.sup._drain_offlock()
        self.assertEqual((merge_free, check_free), ([True], [True]))
        self.assertNotIn(TID, self.sup._offlock_busy)

    def test_the_flow_trigger_runs_with_the_lock_released(self):
        self._ticket()
        free, trigger = self._watched('flow_trigger')
        ran = []

        def _bash(item, ctx, *a, **kw):
            ran.append(item.get('script'))
            return orchestration.StepResult(
                'bash', orchestration.OK, '', False, 0)

        entry = self._entry('STEP_4')
        entry['phase'] = 'IMPLEMENT'
        skip = router_step.Inspector(True, 'skip', '', '')

        def _post_spawn(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write('2026-10-01T00:00:02Z|META|phase-result|info|'
                         '{"phase":"IMPLEMENT","claimed_verdict":"PASS",'
                         '"parse_status":"ok"}\n')
            return router_step.PostSpawn(True, 'complete', '')

        with mock.patch.object(orchestration, 'run_flow_trigger', trigger), \
                mock.patch.object(orchestration, 'run_bash_item', _bash), \
                mock.patch.object(router_step, 'post_spawn',
                                  side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=skip), \
                mock.patch.object(self.sup, 'spawn_phase') as spawn_phase:
            with self.sup._state_lock:
                self.sup._advance_phase_dispatch_locked(
                    TID, entry, 0, 'exit')
                self.assertEqual(free, [])
                # The local scripts did run under the lock, as before.
                self.assertTrue(ran)
                spawn_phase.assert_not_called()
            self.sup._drain_offlock()
        self.assertEqual(free, [True])
        self.assertEqual([c[0][1] for c in spawn_phase.call_args_list],
                         ['STEP_4_5'])

    def test_a_busy_ticket_is_not_dispatched_again(self):
        self._ticket()
        with mock.patch.object(orchestration, 'run_auto_merge') as merge:
            self._reap(drain=False)
            with mock.patch.object(sup_mod._preamble_mod,
                                   'run_preamble') as preamble:
                self.assertFalse(
                    self.sup._dispatch_phase_locked(TID, 'queued'))
            preamble.assert_not_called()
            merge.assert_not_called()

    def test_fleetd_does_not_exit_for_an_update_while_work_is_parked(self):
        self._ticket()
        with mock.patch.object(orchestration, 'run_auto_merge'):
            self._reap(drain=False)
        self.assertTrue(self.sup._version_exit_blocker())

    def test_a_restart_before_the_drain_runs_the_merge_once(self):
        self._ticket()
        self._reap(drain=False)
        self.assertEqual(self._gh_calls('pr merge'), [])
        record = post_dispatch.open_for(self.state_dir, TID)
        self.assertEqual(
            [i['name'] for i in post_dispatch.pending(record)],
            ['auto-merge', post_dispatch.FEEDBACK_NAME])
        # fleetd stops here. A new one finds the record and finishes it.
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'again.pid'))
        self._resume()
        self.assertEqual(self._gh_calls('pr merge'),
                         ['pr merge 12 --squash --auto'])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        # And a second start has nothing left to do.
        self._resume()
        self.assertEqual(len(self._gh_calls('pr merge')), 1)

    def test_a_restart_after_the_merge_does_not_merge_again(self):
        self._ticket()
        self._reap(drain=False)
        record = post_dispatch.open_for(self.state_dir, TID)
        merge = post_dispatch.pending(record)[0]
        post_dispatch.mark(str(self.state_dir), TID, record, merge['key'],
                           orchestration.OK)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'again.pid'))
        self._resume()
        self.assertEqual(self._gh_calls('pr merge'), [])
        # The check still ran, and decided the route.
        self.assertTrue(self._gh_calls('pr view 12 --json state'))
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    # ── a superseded ticket runs no network item ────────────────────────────

    def _supersede(self):
        """What a restart or a stop of the ticket leaves: a fence at the
        record's generation."""
        (self.state_dir / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': 1}))

    def test_a_ticket_superseded_before_the_run_calls_nothing(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self._supersede()
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertNotIn('|META|pr-auto-merge|', self._log())
        self.assertRegex(
            self._log(), r'\|META\|post-dispatch\|warn\|stale record of '
            r'STEP_4_6 gen=1 closed: generation 1 is superseded '
            r'\(fence at 1\); not run: auto-merge, ')
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        self.assertNotIn(TID, self.sup._offlock_busy)
        act.assert_not_called()

    def test_a_ticket_moved_on_before_the_run_calls_nothing(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_2')
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertIn('the ticket is at STEP_2', self._log())
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_a_ticket_superseded_inside_the_merge_item_is_not_merged(self):
        # The item's own first call (the live look at the pull request) is
        # under way when the ticket is restarted.
        self._ticket()
        real = orchestration.read_pr_live

        def _live(*args, **kwargs):
            answer = real(*args, **kwargs)
            self._supersede()
            return answer

        with mock.patch.object(orchestration, 'read_pr_live', _live), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertTrue(self._gh_calls('pr view 12'))
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertEqual(self._gh_calls('api user'), [])
        log = self._log()
        self.assertRegex(
            log, r'\|META\|pr-auto-merge\|warn\|superseded: generation 1 is '
            r'superseded \(fence at 1\), not merging 12\n')
        self.assertNotIn('|META|pr-auto-merge|done|', log)
        self.assertIn('stale record of STEP_4_6', log)
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_a_ticket_superseded_after_the_merge_runs_no_later_item(self):
        self._ticket()
        real = orchestration.run_auto_merge

        def _merge(*args, **kwargs):
            answer = real(*args, **kwargs)
            self._supersede()
            return answer

        with mock.patch.object(orchestration, 'run_auto_merge', _merge), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertEqual(len(self._gh_calls('pr merge')), 1)
        # The feedback check did not go to the network.
        self.assertEqual(self._gh_calls('api user'), [])
        self.assertEqual(self._gh_calls('auth status'), [])
        self.assertRegex(self._log(), r'not run: [^\n]*pr-feedback')
        act.assert_not_called()

    # ── a stop or a cancel during the off-lock window ───────────────────────

    def _stop(self):
        (self.state_dir / 'stop-TEST-1.json').write_text(
            json.dumps({'tickets': [TID]}))

    def test_a_stop_while_the_job_is_parked_calls_nothing(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self._stop()
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertRegex(self._log(), r'stale record of STEP_4_6 [^\n]*'
                         r'the ticket is stopped[^\n]*not run: auto-merge')
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_a_stop_while_the_merge_item_runs_stops_the_merge(self):
        self._ticket()
        real = orchestration.read_pr_live

        def _live(*args, **kwargs):
            answer = real(*args, **kwargs)
            self._stop()
            return answer

        with mock.patch.object(orchestration, 'read_pr_live', _live), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertEqual(self._gh_calls('api user'), [])
        self.assertRegex(self._log(), r'\|META\|pr-auto-merge\|warn\|'
                         r'superseded: the ticket is stopped[^\n]*, '
                         r'not merging 12\n')
        act.assert_not_called()

    def _cancelled(self, seen):
        def _manifest(tid, **kwargs):
            seen.append(kwargs.get('repos_root'))
            return {'stage': 'Canceled'}
        return _manifest

    def test_a_cancel_while_the_job_is_parked_calls_nothing(self):
        self._ticket()
        seen = []
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            with mock.patch.object(sup_mod._gate_hold_mod,
                                   '_read_ticket_manifest',
                                   self._cancelled(seen)):
                self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertIn('the ticket is cancelled', self._log())
        # The manifest is looked up under the ticket's own root.
        self.assertEqual(set(seen), {str(self.tickets)})
        act.assert_not_called()

    def test_a_cancel_while_the_merge_item_runs_stops_the_merge(self):
        self._ticket()
        real = orchestration.read_pr_live
        patches = []

        def _live(*args, **kwargs):
            answer = real(*args, **kwargs)
            patch = mock.patch.object(
                sup_mod._gate_hold_mod, '_read_ticket_manifest',
                self._cancelled([]))
            patch.start()
            patches.append(patch)
            return answer

        try:
            with mock.patch.object(orchestration, 'read_pr_live', _live), \
                    mock.patch.object(self.sup,
                                      '_act_on_next_step_locked') as act:
                self._reap(drain=False)
                self.sup._drain_offlock()
        finally:
            for patch in patches:
                patch.stop()
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertIn('superseded: the ticket is cancelled', self._log())
        act.assert_not_called()

    # ── a job that failed, or stopped with nothing stale, spawns nothing ────

    def _blocked(self, act):
        act.assert_called_once()
        decision = act.call_args[0][1]
        self.assertEqual(decision.kind, phase_mod.NEXT_TERMINAL)
        self.assertEqual(decision.gate_stop_code,
                         orchestration.GATE_STOP_POST_DISPATCH_BLOCKED)

    def test_a_job_that_raises_is_logged_and_spawns_nothing(self):
        self._ticket()

        def _boom(*args, **kwargs):
            raise RuntimeError('made-up failure with a /private/path')

        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            with mock.patch.object(post_dispatch, 'run_pending', _boom):
                self.sup._drain_offlock()
        self.assertRegex(self._log(), r'\|META\|post-dispatch\|warn\|'
                         r'off-lock items not run: RuntimeError\n')
        self.assertNotIn('/private/path', self._log())
        self._blocked(act)
        # The record is still there: the items run at the next dispatch.
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))
        self.assertNotIn(TID, self.sup._offlock_busy)

    def test_a_job_whose_record_is_gone_after_a_failure_spawns_nothing(self):
        self._ticket()

        def _boom(*args, **kwargs):
            post_dispatch.close(str(self.state_dir), TID)
            raise OSError('made-up')

        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            with mock.patch.object(post_dispatch, 'run_pending', _boom):
                self.sup._drain_offlock()
        self.assertIn('off-lock items not run: OSError', self._log())
        self._blocked(act)

    def test_an_item_that_says_superseded_with_nothing_stale_blocks(self):
        # The item saw a supersede the re-check under the lock does not
        # (a stop that was lifted again): no next step on a half-run record.
        self._ticket()

        def _merge(item, ctx, *a, **kw):
            return orchestration.StepResult(
                'auto_merge', orchestration.SUPERSEDED, 'made-up reason',
                False, None)

        with mock.patch.object(orchestration, 'run_auto_merge', _merge), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertRegex(self._log(), r'\|META\|post-dispatch\|warn\|'
                         r'STEP_4_6 auto_merge: stopped as superseded '
                         r'\(made-up reason\)')
        self._blocked(act)
        self.assertEqual(self._gh_calls('api user'), [])
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))

    # ── shutdown ────────────────────────────────────────────────────────────

    def test_a_shutdown_between_items_leaves_the_rest_for_the_next_start(self):
        self._ticket()
        real = orchestration.run_auto_merge

        def _merge(*args, **kwargs):
            answer = real(*args, **kwargs)
            self.sup._shutdown_event.set()
            return answer

        with mock.patch.object(orchestration, 'run_auto_merge', _merge), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertEqual(len(self._gh_calls('pr merge')), 1)
        self.assertEqual(self._gh_calls('api user'), [])
        record = post_dispatch.open_for(self.state_dir, TID)
        self.assertEqual([i['name'] for i in post_dispatch.pending(record)],
                         [post_dispatch.FEEDBACK_NAME])
        act.assert_not_called()
        self.assertNotIn('stale record', self._log())

    def test_a_shutdown_before_the_drain_runs_no_job(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._shutdown_event.set()
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_the_merge_path_refuses_on_its_own_when_told_it_is_stale(self):
        # The check is in the merge path, not only in its caller.
        self._ticket()
        with self.sup._state_lock:
            self._reap(drain=False)
        record = post_dispatch.open_for(self.state_dir, TID)
        ctx = self.sup._post_dispatch_ctx(TID, record)
        ctx['superseded'] = lambda: 'generation 1 is superseded (fence at 9)'
        result = orchestration.run_auto_merge({'kind': 'auto_merge'}, ctx)
        self.assertEqual(result.status, orchestration.SUPERSEDED)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def _resume(self):
        preamble = mock.Mock()
        preamble.action = 'continue'
        preamble.fields = {'LOG_FILE': str(self.log_file), 'HB_LOG_FILE': '',
                           'ENV_FILE': str(self.env_file)}
        no_retro = router_step.RetroCheck(False, (), False, True, '')
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_6')
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=preamble), \
                mock.patch.object(self.sup, '_router_step_prescan_locked',
                                  return_value=False), \
                mock.patch.object(router_step, 'retro_check',
                                  return_value=no_retro), \
                mock.patch.object(self.sup, 'spawn_phase'), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal', return_value=[]):
            self.sup._dispatch_phase_locked(TID, 'orphan-reconcile')
            self.sup._drain_offlock()


# ── carried from PR 1's review: a narrower environment per item ─────────────

class ItemEnvironmentTest(_Base):

    def test_the_merge_and_the_check_see_github_and_never_the_tracker(self):
        self._ticket()
        self._reap()
        self.assertTrue(self._gh_calls('pr merge'))
        self.assertEqual(set(self.seen.read_text().split()), {'github'})

    def test_a_local_script_sees_neither_credential(self):
        seen = self.root / 'bash.seen'
        lib = self.root / 'lib'
        lib.mkdir()
        (lib / 'peek.sh').write_text(
            '#!/usr/bin/env bash\n'
            f'echo "${{LINEAR_API_KEY:-none}} '
            f'${{GITHUB_PERSONAL_ACCESS_TOKEN:-none}}" > "{seen}"\n')
        ctx = self.sup._post_dispatch_ctx(
            TID, {'log_file': str(self.log_file), 'env_file': ''})
        orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'peek.sh'}, ctx, lib_dir=lib)
        self.assertEqual(seen.read_text().split(), ['none', 'none'])

    def test_the_trigger_gets_the_tracker_group_only(self):
        ctx = self.sup._post_dispatch_ctx(
            TID, {'log_file': str(self.log_file), 'env_file': ''})
        env = orchestration._item_env(
            ctx, {'kind': 'flow_trigger', 'trigger': 'implement-complete'})
        self.assertEqual(env.get('LINEAR_API_KEY'), 'not-a-real-key')
        self.assertNotIn('GITHUB_PERSONAL_ACCESS_TOKEN', env)


if __name__ == '__main__':
    unittest.main()
