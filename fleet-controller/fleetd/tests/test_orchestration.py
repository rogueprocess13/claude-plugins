"""
Tests for fleetd's non-agent orchestration executor (fleetd/orchestration.py).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_orchestration.py -v

The module's whole claim is that no between-phase step is left implicit, so
the first test is the one that would catch a regression of that claim: every
`kind` the shipped table declares is either executed here or named as
deliberately-not-ours. A new kind added to the table with no runner would
otherwise reach production as a silent no-op — the table saying a step runs
and the supervisor quietly not running it.

The auto-merge tests carry the two orderings that were wrong before: the PR
number must be resolved *before* the integration guard reads it (in SKILL.md
it was assigned after, so the guard inspected an unset variable and guarded
nothing), and the outcome must come from `META|outcome-label|info|` and not
from the IMPLEMENT terminal, which does not carry Smooth/Rough/Hard at all.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import orchestration  # noqa: E402
from fleetd.phase_dispatch import DispatchTable  # noqa: E402

from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import _merge_rule  # noqa: E402

# This checkout's ticket-auto-pipeline/lib: where `autonomy.sh` and the
# merge-rule table shared with the bash tests live.
TICKET_AUTO_LIB = (Path(__file__).resolve().parents[3]
                   / 'ticket-auto-pipeline' / 'lib')
MERGE_RULE_TABLE = TICKET_AUTO_LIB / 'tests' / 'fixtures' / 'merge-rule' / 'table.tsv'


def setUpModule():
    # GitHub #648: never run the installed ~/.claude/skills copy of flow.sh
    # or its libs, and never write under the real home.
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE_PATH = (
    REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
    / 'dispatch-table.json'
)
TICKET_AUTO_LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'


class TestTableCoverage(unittest.TestCase):
    """No declared orchestration step may be implicit."""

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def _declared_kinds(self):
        kinds = set()
        for step_id in self.table.step_ids():
            for when in ('pre_dispatch', 'post_dispatch'):
                for item in orchestration.orchestration_items(
                        self.table, step_id, when):
                    kinds.add(item.get('kind'))
        return kinds

    def test_every_declared_kind_has_a_runner(self):
        unknown = self._declared_kinds() - orchestration.KNOWN_KINDS
        self.assertEqual(unknown, set(),
                         f'dispatch-table.json declares kinds with no runner: '
                         f'{sorted(unknown)}')

    def test_the_two_unimplemented_kinds_are_the_expected_two(self):
        # Named rather than counted, so adding a third silently is a failure.
        # `inspector` is a spawn and belongs to the dispatch loop; `preflight`
        # asks about the agent session's MCP reachability, which fleetd cannot
        # answer for a process it has not started.
        gap = orchestration.KNOWN_KINDS - orchestration.IMPLEMENTED_KINDS
        self.assertEqual(gap, {'inspector', 'preflight'})

    def test_the_implement_step_still_declares_its_four_effects(self):
        # Order is significant and asserted: it is the manual router's
        # (phase-dispatch-complete, design D5). outcome-label-check.sh writes
        # the label the auto-merge check later reads, and the flow trigger
        # that moves the ticket out of Ready comes last, after the inspector.
        items = orchestration.orchestration_items(
            self.table, 'STEP_4', 'post_dispatch')
        names = [i.get('script') or i.get('trigger') or i['kind']
                 for i in items]
        self.assertEqual(names, [
            'return-completeness-check.sh',
            'outcome-label-check.sh',
            'planned-feedback-write.sh',
            'inspector',
            'implement-complete',
        ])

    def test_an_unknown_step_yields_no_items_rather_than_raising(self):
        self.assertEqual(
            orchestration.orchestration_items(self.table, 'STEP_NOPE',
                                              'post_dispatch'), [])


class TestBlockingPolicy(unittest.TestCase):
    """Escalation is read from the table, never decided in Python."""

    def test_explicit_non_blocking_fields_are_honoured(self):
        for item in ({'kind': 'bash', 'blocking': False},
                     {'kind': 'bash', 'enforcement': 'warn-only'},
                     {'kind': 'bash', 'on_failure': 'log_and_continue'}):
            with self.subTest(item=item):
                self.assertFalse(orchestration._is_blocking(item))

    def test_gate_stop_is_blocking(self):
        self.assertTrue(orchestration._is_blocking(
            {'kind': 'flow_trigger', 'on_failure': 'gate_stop'}))

    def test_an_unstated_bash_gate_defaults_to_blocking(self):
        # A bash check between phases exists to gate something; the advisory
        # ones say so explicitly, so silence has to mean blocking.
        self.assertTrue(orchestration._is_blocking({'kind': 'bash'}))
        self.assertFalse(orchestration._is_blocking({'kind': 'inspector'}))


class TestSequencing(unittest.TestCase):
    """Order, and the stop-at-the-first-blocking-failure rule."""

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)
        self.ran = []

    def _runner(self, status, blocking):
        def run(item, ctx, lib_dir=None):
            self.ran.append(item.get('script') or item.get('trigger')
                            or item['kind'])
            return orchestration.StepResult(item['kind'], status, '', blocking,
                                            None)
        return run

    def test_items_run_in_table_order(self):
        runners = {k: self._runner(orchestration.OK, False)
                   for k in orchestration.KNOWN_KINDS}
        orchestration.run_step_orchestration(
            self.table, 'STEP_4', 'post_dispatch', {'tid': 'CRE-1'},
            runners=runners)
        self.assertEqual(self.ran[:3], ['return-completeness-check.sh',
                                        'outcome-label-check.sh',
                                        'planned-feedback-write.sh'])
        self.assertEqual(self.ran[-1], 'implement-complete')

    def test_a_blocking_failure_stops_the_sequence(self):
        runners = {k: self._runner(orchestration.FAILED, True)
                   for k in orchestration.KNOWN_KINDS}
        results = orchestration.run_step_orchestration(
            self.table, 'STEP_4', 'post_dispatch', {'tid': 'CRE-1'},
            runners=runners)
        self.assertEqual(len(self.ran), 1)
        self.assertEqual(len(results), 1)

    def test_an_advisory_failure_does_not_stop_the_sequence(self):
        # An observation that halted a ticket would make the pipeline less
        # reliable for having been instrumented.
        runners = {k: self._runner(orchestration.FAILED, False)
                   for k in orchestration.KNOWN_KINDS}
        orchestration.run_step_orchestration(
            self.table, 'STEP_4', 'post_dispatch', {'tid': 'CRE-1'},
            runners=runners)
        self.assertEqual(len(self.ran), 5)

    def test_a_kind_with_no_runner_is_loud(self):
        results = orchestration.run_step_orchestration(
            self.table, 'STEP_4', 'post_dispatch', {'tid': 'CRE-1'},
            runners={})
        self.assertTrue(all(r.status == orchestration.UNSUPPORTED
                            for r in results))


class TestAutoMerge(unittest.TestCase):

    BRANCH = ('2026-09-03T09:00:00Z|META|branch-context|info|base=develop;'
              'integration=;source=default;ticket=feat/cre-2;'
              'uat-policy=per-ticket;merge-policy=')
    OUTCOME = '2026-09-03T10:00:00Z|META|outcome-label|info|Smooth'
    PR_LINE = '2026-09-03T10:05:00Z|PR-REVIEW|checkout-pr|done|412'
    # A passed review as `router-step.sh post-spawn` and the bracket close
    # leave it: the anchor, the parsed result, the `done|OK` terminal.
    REVIEW_OPEN = ('2026-09-03T10:04:00Z|PR-REVIEW|pr-review|waiting|'
                   'Agent launched')
    REVIEW_OK = (
        '2026-09-03T10:06:00Z|META|phase-route-anchor|info|PR-REVIEW '
        'attempt=1\n'
        '2026-09-03T10:06:00Z|META|phase-result|info|{"phase":"PR-REVIEW",'
        '"claimed_verdict":"PASS","parse_status":"ok"}\n'
        '2026-09-03T10:06:01Z|PR-REVIEW|pr-review|done|OK — Verdict: fine')
    # What a test's log ends with: the recorded PR inside a passed review.
    PR = REVIEW_OPEN + '\n' + PR_LINE + '\n' + REVIEW_OK

    # The head commit and base the fake GitHub answers, and the review's
    # record of them (merge-at-reviewed-commit): the merge is at that
    # commit. Since task 6.8 a log with no record never merges.
    OID = 'c' * 40
    FIND_PR = '2026-09-03T10:04:30Z|PR-REVIEW|find-pr|start|Finding PR'
    RECORD = f'2026-09-03T10:04:40Z|META|pr-reviewed|info|acme/app#412 {OID} develop'
    PR = (REVIEW_OPEN + '\n' + FIND_PR + '\n' + RECORD + '\n' + PR_LINE
          + '\n' + REVIEW_OK)

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.log = Path(self._tmp.name) / 'CRE-2-pipeline.log'
        self.log.write_text('\n'.join([
            self.BRANCH, self.OUTCOME, self.PR]) + '\n')
        # CI of the commit (every pull request since merge-at-reviewed-
        # commit): green, never a real gh.
        checks = mock.patch.object(orchestration, 'epic_checks',
                                   return_value=('', ''))
        checks.start()
        self.addCleanup(checks.stop)
        lib = mock.patch.dict(os.environ,
                              {'CLAUDE_SKILLS_LIB': str(TICKET_AUTO_LIB)})
        lib.start()
        self.addCleanup(lib.stop)
        self.calls = []
        self._real_gh = orchestration._gh
        orchestration._gh = self._fake_gh
        # The PR's head is the ticket's own recorded branch unless a test
        # says otherwise — the one shape auto-merge may act on.
        self.gh_returns = {'headRefName': 'feat/cre-2'}

    def tearDown(self):
        orchestration._gh = self._real_gh
        self._tmp.cleanup()

    def _fake_gh(self, args, timeout, env=None):
        self.calls.append(args)
        if args[:2] == ['pr', 'view']:
            # The head ref and the state are read in one call.
            head = self.gh_returns.get('headRefName')
            if head is None:
                return None
            oid = self.gh_returns.get('headRefOid', self.OID)
            if '--jq' in args:
                # The fresh read right before the merge (_still_bound).
                return f'{oid} develop'
            return json.dumps({'headRefName': head,
                               'state': self.gh_returns.get('state', 'OPEN'),
                               'baseRefName': 'develop', 'headRefOid': oid})
        for key, value in self.gh_returns.items():
            if key in args:
                return value
        return ''

    def _ctx(self, **over):
        ctx = {'tid': 'CRE-2', 'LOG_FILE': str(self.log), 'autonomy': 'auto',
               'complexity': 'simple', 'integration_branch': ''}
        ctx.update(over)
        return ctx

    def test_merges_when_every_condition_holds(self):
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.OK)
        self.assertIn(['pr', 'merge', '412', '--squash', '--match-head-commit', self.OID], self.calls)

    def test_wired_through_step_4_6s_own_post_dispatch(self):
        # task 10.1.7 — confirms the table-driven path (the real STEP_4_6
        # entry, not a hand-called run_auto_merge) reaches the merge, given a
        # ctx populated the way the eventual dispatch wiring will populate
        # it (autonomy/integration_branch from PreambleResult.fields,
        # complexity from resolve_ticket_complexity).
        table = DispatchTable.load(TABLE_PATH)
        results = orchestration.run_step_orchestration(
            table, 'STEP_4_6', 'post_dispatch', self._ctx())
        self.assertIn(['pr', 'merge', '412', '--squash', '--match-head-commit', self.OID], self.calls)
        self.assertTrue(any(r.kind == 'auto_merge' and r.status == orchestration.OK
                            for r in results))

    def test_manual_mode_never_merges(self):
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx(autonomy='manual'))
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertEqual(self.calls, [])

    def test_an_epic_merge_policy_never_merges(self):
        # DET-RV-4: merge_blocked_reason's rule — any epic Merge Policy means
        # a human merges. run_auto_merge used to ignore it entirely.
        for policy in ('manual', 'on-all-children-done'):
            self.calls = []
            result = orchestration.run_auto_merge(
                {'kind': 'auto_merge'}, self._ctx(merge_policy=policy))
            self.assertEqual(result.status, orchestration.SKIPPED, policy)
            self.assertNotIn(['pr', 'merge', '412', '--squash', '--match-head-commit', self.OID],
                             self.calls)
        self.assertIn('MERGE_AUTHORIZATION', self.log.read_text())

    def test_an_empty_merge_policy_still_merges(self):
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx(merge_policy=''))
        self.assertEqual(result.status, orchestration.OK)

    def _mode_log(self, *modes, outcome='Smooth', tail=()):
        """Rewrite the log with these recorded modes, in order."""
        lines = [f'2026-09-03T08:59:00Z|META|autonomy|info|{m}' for m in modes]
        lines.append(self.BRANCH)
        if outcome is not None:
            lines.append(
                f'2026-09-03T10:00:00Z|META|outcome-label|info|{outcome}')
        lines.append(self.PR)
        lines.extend(tail)
        self.log.write_text('\n'.join(lines) + '\n')

    def _merge(self, **over):
        return orchestration.run_auto_merge(
            {'kind': 'auto_merge'}, self._ctx(**over),
            lib_dir=TICKET_AUTO_LIB)

    def test_a_complex_ticket_never_merges(self):
        # Re-scoped to semi-auto (auto-mode-no-complexity-hold, D6): outside
        # mode `auto` a complex ticket is a person's to merge, Smooth or not.
        self._mode_log('semi-auto')
        result = self._merge(autonomy='semi-auto', complexity='complex')
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertEqual(result.detail, 'complexity=complex')
        self.assertFalse(self._merge_called())

    def test_a_complex_ticket_with_no_recorded_mode_never_merges(self):
        # The log this class sets up records no mode: effective mode manual.
        result = self._merge(complexity='complex')
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())

    def test_a_smooth_complex_ticket_merges_in_auto(self):
        self._mode_log('auto')
        result = self._merge(complexity='complex')
        self.assertEqual(result.status, orchestration.OK)
        self.assertIn(['pr', 'merge', '412', '--squash', '--match-head-commit', self.OID], self.calls)

    def test_a_rough_complex_ticket_never_merges_in_auto(self):
        for outcome in ('Rough', 'Hard', None, 'smooth'):
            with self.subTest(outcome=outcome):
                self.calls = []
                self._mode_log('auto', outcome=outcome)
                result = self._merge(complexity='complex')
                self.assertEqual(result.status, orchestration.SKIPPED)
                self.assertFalse(self._merge_called())

    def test_a_forged_auto_line_does_not_loosen(self):
        # A semi-auto ticket whose log later gains an `auto` line, restarted
        # with autonomy=auto: the strictest line is the mode.
        self._mode_log('semi-auto', tail=(
            '2026-09-03T10:06:00Z|META|autonomy|info|auto',))
        result = self._merge(complexity='complex')
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())

    def test_a_recorded_manual_mode_beats_the_requested_one(self):
        self._mode_log('manual', 'auto')
        for complexity in ('simple', 'complex'):
            with self.subTest(complexity=complexity):
                result = self._merge(complexity=complexity)
                self.assertEqual(result.status, orchestration.SKIPPED)
                self.assertEqual(result.detail, 'autonomy=manual')
        self.assertFalse(self._merge_called())

    def test_unknown_complexity_never_merges_in_auto(self):
        self._mode_log('auto')
        for complexity in ('', 'openspec', 'Complex'):
            with self.subTest(complexity=complexity):
                result = self._merge(complexity=complexity)
                self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())

    def test_a_failed_autonomy_call_reads_as_manual(self):
        # No autonomy.sh in the lib dir: the complex rule stands, and a
        # recorded mode that cannot be read stops a simple ticket too.
        self._mode_log('auto')
        with tempfile.TemporaryDirectory() as empty:
            self.assertEqual(
                orchestration.effective_autonomy(self.log, empty), 'manual')
            for complexity in ('simple', 'complex'):
                with self.subTest(complexity=complexity):
                    result = orchestration.run_auto_merge(
                        {'kind': 'auto_merge'},
                        self._ctx(complexity=complexity), lib_dir=empty)
                    self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())

    def test_effective_autonomy_reads_the_strictest_line(self):
        self._mode_log('auto', 'semi-auto', 'auto')
        self.assertEqual(
            orchestration.effective_autonomy(self.log, TICKET_AUTO_LIB),
            'semi-auto')
        self.assertEqual(
            orchestration.effective_autonomy('/nope/x.log', TICKET_AUTO_LIB),
            'manual')

    def test_a_simple_ticket_merges_in_both_recorded_modes(self):
        for mode in ('auto', 'semi-auto'):
            with self.subTest(mode=mode):
                self.calls = []
                self._mode_log(mode)
                result = self._merge(autonomy=mode)
                self.assertEqual(result.status, orchestration.OK)

    def test_the_outcome_comes_from_the_label_line_not_the_terminal(self):
        # The IMPLEMENT terminal does not carry Smooth/Rough/Hard, so a
        # pipeline whose label line says Rough must not merge however its
        # implement phase ended.
        self.log.write_text(
            '2026-09-03T10:00:00Z|META|outcome-label|info|Rough\n'
            '2026-09-03T10:01:00Z|IMPLEMENT|implement|done|Smooth\n'
            + self.PR + '\n')
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertIn('Rough', result.detail)

    def test_an_integration_pr_is_guarded(self):
        # The guard that was dead in SKILL.md: it read the PR number above the
        # line that assigned it, so it inspected an unset variable.
        self.gh_returns = {'headRefName': 'epic/thing'}
        result = orchestration.run_auto_merge(
            {'kind': 'auto_merge'}, self._ctx(integration_branch='epic/thing'))
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertNotIn(['pr', 'merge', '412', '--squash', '--match-head-commit', self.OID],
                         self.calls)
        self.assertIn('INTEGRATION_PR_GUARD', self.log.read_text())

    def test_a_ticket_pr_targeting_the_epic_branch_still_merges(self):
        # The ordinary case under a shared epic branch: base is the epic
        # branch, head is the ticket branch. Guarding on the base would stop
        # every child ticket merging.
        self.gh_returns = {'headRefName': 'feat/cre-2'}
        result = orchestration.run_auto_merge(
            {'kind': 'auto_merge'}, self._ctx(integration_branch='epic/thing'))
        self.assertEqual(result.status, orchestration.OK)

    def test_an_unreadable_head_ref_refuses_to_merge(self):
        # Cannot establish it is not an integration PR. An auto-merged
        # integration PR is not undoable by the pipeline, so absence of
        # evidence has to mean no merge here.
        self.gh_returns = {'headRefName': None}
        result = orchestration.run_auto_merge(
            {'kind': 'auto_merge'}, self._ctx(integration_branch='epic/thing'))
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertNotIn(['pr', 'merge', '412', '--squash', '--match-head-commit', self.OID],
                         self.calls)

    def _merge_called(self):
        return any(args[:2] == ['pr', 'merge'] for args in self.calls)

    def test_a_non_numeric_pr_number_never_merges(self):
        # Track 0.1: the PR number is agent-written text. Anything but a bare
        # number is refused before gh is ever asked about it.
        for bad in ('#412', 'PR 412', '412a', '-1', '412 413', '0x1f'):
            with self.subTest(pr=bad):
                self.calls = []
                self.log.write_text('\n'.join([
                    self.BRANCH, self.OUTCOME, self.REVIEW_OPEN,
                    f'2026-09-03T10:05:00Z|PR-REVIEW|checkout-pr|done|{bad}',
                    self.REVIEW_OK]) + '\n')
                result = orchestration.run_auto_merge(
                    {'kind': 'auto_merge'}, self._ctx())
                self.assertEqual(result.status, orchestration.SKIPPED)
                self.assertEqual(self.calls, [])
                self.assertIn('PR_NUMBER_INVALID', self.log.read_text())

    def test_a_pr_whose_head_is_another_branch_never_merges(self):
        # Track 0.1: a valid number copied from another ticket would merge
        # that ticket's PR. The head must be this ticket's recorded branch.
        self.gh_returns = {'headRefName': 'feat/cre-9'}
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())
        self.assertIn('PR_HEAD_MISMATCH', self.log.read_text())
        self.assertIn('feat/cre-9', result.detail)

    def test_no_recorded_ticket_branch_never_merges(self):
        # Nothing to compare the head against is not a pass.
        self.log.write_text(self.OUTCOME + '\n' + self.PR + '\n')
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())
        self.assertIn('PR_BRANCH_UNRECORDED', self.log.read_text())

    def test_an_empty_ticket_field_counts_as_unrecorded(self):
        self.log.write_text(
            self.BRANCH.replace('ticket=feat/cre-2', 'ticket=') + '\n'
            + self.OUTCOME + '\n' + self.PR + '\n')
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())

    def test_an_unreadable_head_ref_refuses_even_without_an_epic(self):
        # Before Track 0.1 the head was read only under an integration
        # branch; a plain ticket PR was merged on the number alone.
        self.gh_returns = {'headRefName': None}
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertFalse(self._merge_called())
        self.assertIn('PR_HEAD_UNREADABLE', self.log.read_text())

    def test_the_latest_branch_context_is_the_record(self):
        self.log.write_text(
            self.BRANCH.replace('feat/cre-2', 'feat/old') + '\n'
            + self.BRANCH + '\n' + self.OUTCOME + '\n' + self.PR + '\n')
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.OK)
        self.assertIn(['pr', 'merge', '412', '--squash', '--match-head-commit', self.OID],
                      self.calls)

    def test_no_pr_number_is_a_skip_not_a_failure(self):
        self.log.write_text('\n'.join([
            self.BRANCH, self.OUTCOME, self.REVIEW_OPEN, self.REVIEW_OK])
            + '\n')
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertIn('MERGE_INPUT_MISSING: PR number', self.log.read_text())

    def test_a_failed_merge_never_blocks(self):
        self.gh_returns = {'headRefName': 'feat/cre-2', 'merge': None}
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self._ctx())
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertFalse(result.blocking)


class TestRecordedEnv(unittest.TestCase):
    """`_recorded_env`, the copy of `merge_env_ticket_reason` (owner
    decision Q2): every source, and "not there" against "cannot be read"."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(__import__('shutil').rmtree, self.tmp, True)
        self.root = Path(self.tmp)
        self.log = self.root / 'T-1-pipeline.log'
        self.base = self.root / '.ticket-auto' / 'initiatives'
        self.manifest = (self.base / '_adhoc' / 'tickets' / 'T-1' / 'planner'
                         / 'manifest.json')

    def _env(self, tid='T-1', log=None, ticket_env=''):
        return orchestration._recorded_env(
            str(self.log if log is None else log), self.tmp, tid, ticket_env)

    def _manifest(self, text):
        (self.base / '_index').mkdir(parents=True, exist_ok=True)
        (self.base / '_index' / 'T-1.initiative').write_text('_adhoc\n')
        self.manifest.parent.mkdir(parents=True, exist_ok=True)
        self.manifest.write_text(text)

    def test_no_environment_passes(self):
        # No manifest, no log; then a log with no branch-context line (most
        # logs today), one with no env field and one with an empty field.
        self.assertEqual(self._env(), '')
        self.log.write_text('2026|META|run-id|info|x\n')
        self.assertEqual(self._env(), '')
        self._manifest('{"id": "T-1"}')
        with open(self.log, 'a') as fh:
            fh.write('2026|META|branch-context|info|base=main;ticket=feat\n')
        self.assertEqual(self._env(), '')
        with open(self.log, 'a') as fh:
            fh.write('2026|META|branch-context|info|base=main;env=\n')
        self.assertEqual(self._env(), '')
        self.assertEqual(orchestration._recorded_env('', '', '', ''), '')

    def test_each_source_blocks(self):
        self.assertEqual(self._env(ticket_env='demo'), 'demo')
        self.log.write_text('2026|META|branch-context|info|base=d;env=demo\n')
        self.assertEqual(self._env(), 'demo')
        self.log.unlink()
        self._manifest('{"id": "T-1", "env": "demo"}')
        self.assertEqual(self._env(), 'demo')
        self._manifest('{"id": "T-1", "env_carry": {"repo": "r"}}')
        self.assertEqual(self._env(), 'carry')

    def test_fleetds_own_record_comes_first(self):
        """A worker can empty every other source; fleetd's record still
        blocks, and an empty or unknown one hides none of the others."""
        self._manifest('{"id": "T-1"}')
        self.log.write_text('2026|META|branch-context|info|base=d;env=\n')

        def env(control, ticket_env=''):
            return orchestration._recorded_env(
                str(self.log), self.tmp, 'T-1', ticket_env,
                orchestration._control_env(control))
        demo = {'branch_ext': {'env': 'demo', 'source': 'default'}}
        none = {'branch_ext': {'env': '', 'source': 'default'}}
        self.assertEqual(env(demo), 'demo')
        self.assertEqual(env(demo, 'other'), 'demo')
        for control in (None, {'loaded': False}, {'branch_ext': None}, none):
            with self.subTest(control=control):
                self.assertEqual(env(control), '')
                self.assertEqual(env(control, 'other'), 'other')
        self.log.write_text('2026|META|branch-context|info|base=d;env=demo\n')
        self.assertEqual(env(none), 'demo')
        self.manifest.write_text('{"id": ')
        self.assertIsNone(env(none))
        self.assertEqual(env(demo), 'demo')

    def test_unreadable_is_none(self):
        self._manifest('{"id": ')
        self.assertIsNone(self._env())
        real = self.root / 'real.json'
        real.write_text('{"id": "T-1"}')
        self.manifest.unlink()
        self.manifest.symlink_to(real)
        self.assertIsNone(self._env())
        self.manifest.unlink()
        self._manifest('{"id": "T-1"}')
        (self.base / '_index' / 'T-1.initiative').write_text('not an/init\n')
        self.assertIsNone(self._env())
        (self.base / '_index' / 'T-1.initiative').write_text('_adhoc\n')
        self.assertEqual(self._env(), '')
        logdir = self.root / 'dir-pipeline.log'
        logdir.mkdir()
        self.assertIsNone(self._env(log=logdir))

    def test_decide_merge_skips_on_none(self):
        self.assertIn('env=unreadable', orchestration.ENV_TICKET_REASON.format(
            env='unreadable'))


class TestMergeRuleParity(unittest.TestCase):
    """One table, three copies of the merge rule (task 3.5).

    `ticket-auto-pipeline/lib/tests/fixtures/merge-rule/table.tsv` is asked
    of `pr-merge-gate.sh` and `auto-merge.sh` by `test-pr-merge-gate.sh`
    (`test_merge_rule_table_both_bash_paths`) and of `run_auto_merge` here.
    A row that one copy answers differently fails one of the two tests.
    """

    def test_run_auto_merge_answers_every_row_as_the_table_says(self):
        rows = _merge_rule.rows()
        self.assertGreaterEqual(len(rows), 30)
        self.assertGreaterEqual(len([r for r in rows if r[5]]), 8)
        # The epic rows are asked here too (auto-mode-epic-child-merge).
        self.assertGreaterEqual(len([r for r in rows if r[6] == 'epic']),
                                15)
        real_gh = orchestration._gh
        real_run = orchestration._helper.run_helper
        calls = []
        now = {'case': '', 'target': 'base', 'reviewed': 'match'}

        def fake_gh(args, timeout, env=None):
            calls.append(args)
            epic = now['target'] == 'epic'
            if 'headRefOid,baseRefName' in args:
                # The fresh read right before a merge (_still_bound,
                # _merge_checked): the head and base the row's view says.
                n = args[2]
                return _merge_rule.oid(n) + (
                    ' ' + _merge_rule.EPIC_BRANCH if epic and n == '12'
                    else ' main')
            if args[:2] == ['pr', 'view']:
                if epic:
                    return _merge_rule.epic_pr_view(now['case'], args)
                return _merge_rule.pr_view_json(now['case'], args,
                                                now['reviewed'])
            if args[:2] == ['repo', 'view'] and epic:
                return _merge_rule.epic_repo_view(now['case'])
            return ''

        def fake_run(helper_id, args, **kw):
            if helper_id == 'gh' and args[1:3] == ['pr', 'checks']:
                calls.append(args[1:])
                if now['case'] == 'checks-pending':
                    # gh's exit 8: a check still runs (MERGE_SET_OPEN).
                    return subprocess.CompletedProcess(
                        args, 8, '[{"name":"ci","bucket":"pending"}]', '')
                return subprocess.CompletedProcess(args, 0, '[]', '')
            return real_run(helper_id, args, **kw)

        # The script of a set runs for real in test_auto_merge_supervisor.py.
        real_set = orchestration._check_set
        orchestration._gh = fake_gh
        orchestration._helper.run_helper = fake_run
        def fake_check_set(ctx, inputs, pairs, lib, base):
            # pr-set-merge.sh exit 6 on a `moved` row (acme/api #7 was
            # reviewed at another commit); else every one checked.
            if now['reviewed'] == 'moved':
                return [], ('acme/api#7: its head commit is not the one '
                            'that was reviewed; review it again'), \
                    orchestration.REVIEWED_HEAD_MOVED
            return [(r, n, _merge_rule.oid(n), base or 'main')
                    for r, n in pairs], '', ''
        orchestration._check_set = fake_check_set
        try:
            for (score, req, logmode, outcome, want, case, target,
                 reviewed) in rows:
                want = _merge_rule.fleetd_want(want)
                with self.subTest(score=score, requested=req, log=logmode,
                                  outcome=outcome, case=case,
                                  target=target, reviewed=reviewed), \
                        tempfile.TemporaryDirectory() as tmp:
                    del calls[:]
                    now.update(case=case, target=target, reviewed=reviewed)
                    log = Path(tmp) / 'TEST-7-pipeline.log'
                    log.write_text('\n'.join(_merge_rule.log_lines(
                        logmode, outcome, case, target=target,
                        reviewed=reviewed)) + '\n')
                    ctx = {'tid': 'TEST-7', 'LOG_FILE': str(log),
                           'REPOS_ROOT': tmp,
                           'autonomy': req,
                           'complexity': '' if score == 'none' else score,
                           'integration_branch': '', 'merge_policy': ''}
                    if target == 'epic':
                        _merge_rule.write_epic_manifest(tmp, case)
                        ctx['merge_policy'] = 'manual'
                    _merge_rule.write_assumed(
                        case, tmp, Path(tmp) / 'TEST-7--fix-thing')
                    _merge_rule.write_env(case, tmp)
                    if case == 'ledger-absent':
                        # FLEET_CONTROL_FACTS on, the ledger not read yet.
                        ctx['control_facts'] = _ControlStub(None)
                    if case in _merge_rule.EPIC_CF:
                        ctx['control_facts'] = _ControlStub(
                            _merge_rule.epic_control_facts(case),
                            held=case == 'epic-cf-directive-hold')
                    result = orchestration.run_auto_merge(
                        {'kind': 'auto_merge'}, ctx, lib_dir=TICKET_AUTO_LIB)
                    merges = [a for a in calls if a[:2] == ['pr', 'merge']
                              or a[0] == 'api']
                    text = log.read_text()
                    self.assertEqual(bool(merges), _merge_rule.merges(want),
                                     text)
                    self.assertEqual(result.status == orchestration.OK,
                                     want in ('yes', 'observed'))
                    # Every merge is bound to the commit, never --auto.
                    for m in merges:
                        self.assertNotIn('--auto', m)
                        self.assertTrue(
                            '--match-head-commit' in m
                            or any(a.startswith('sha=') for a in m), m)
                    # Task 6.8: no row merges with the old warn line.
                    self.assertNotIn('reviewed-commit-unrecorded', text)
                    if want == 'rereview':
                        self.assertIn(result.code,
                                      orchestration.REVIEWED_REREVIEW_CODES)
                        self.assertIn('|META|pr-auto-merge|skip|REVIEWED_',
                                      text)
                    self.assertEqual(
                        '|META|auto-merge|info|observed: merged by worker'
                        in text, want == 'observed')
                    if want in ('no', 'rereview'):
                        # Never silent: every skip names its reason.
                        self.assertIn('|META|pr-auto-merge|skip|', text)
                    if case in _merge_rule.REPO_UNKNOWN:
                        self.assertIn('|META|pr-auto-merge|skip|'
                                      'MERGE_INPUT_MISSING: repo, ', text)
                    if case in _merge_rule.ASSUMED and want == 'no':
                        self.assertIn('|META|pr-auto-merge|skip|'
                                      'MERGE_AUTHORIZATION: '
                                      + _merge_rule.assumed_reason(case),
                                      text)
                    if case in _merge_rule.ENV_REASONS:
                        self.assertIn('|META|pr-auto-merge|skip|'
                                      'MERGE_AUTHORIZATION: '
                                      + _merge_rule.ENV_REASONS[case], text)
                    if case == 'checks-pending':
                        self.assertIn('|META|pr-auto-merge|skip|'
                                      'MERGE_SET_OPEN: ', text)
                    if case in _merge_rule.MERGE_SET and merges:
                        self.assertEqual(
                            [m[1] for m in merges],
                            [f'repos/{repo}/pulls/{number}/merge'
                             for number, repo
                             in _merge_rule.PR_CREATED[case]])
                    if target == 'epic' and want != 'rereview':
                        self._epic_lines(score, outcome, want, case, text,
                                         merges)
        finally:
            orchestration._gh = real_gh
            orchestration._helper.run_helper = real_run
            orchestration._check_set = real_set

    def _epic_lines(self, score, outcome, want, case, text, merges):
        """The log lines of an epic row: the info line before a merge, and
        the warn line of a read that failed."""
        cls = score if score in ('simple', 'complex') else 'unknown'
        out = ('Hard' if 'Hard' in outcome else 'Rough' if 'Rough' in outcome
               else 'unknown' if not outcome else outcome)
        info = (f'|META|merge-rule|info|epic-child: base=epic/demo '
                f'class={cls} outcome={out}')
        self.assertEqual(info in text, want == 'yes', text)
        if want == 'yes':
            self.assertLess(text.index(info),
                            text.index('|META|pr-auto-merge|done|'))
            self.assertNotIn('Merge Policy', text)
            # Bound to the commit judged.
            self.assertEqual(merges[0][-2:],
                             ['--match-head-commit', _merge_rule.SHA])
        warn = {'epic-base-unreadable': 'base-unreadable',
                'epic-cf-directive-unverified':
                    'control-directive-not-verified'}.get(case)
        self.assertEqual(
            text.count('|META|merge-rule|warn|epic-child-unavailable: '),
            1 if warn else 0, text)
        if warn:
            self.assertIn('epic-child-unavailable: ' + warn, text)
        if case == 'epic-cf-directive-hold':
            self.assertIn('|META|pr-auto-merge|skip|DIRECTIVE_CHANGED: ',
                          text)
        if case == 'epic-cf-pr-unverified':
            self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: ', text)


class TestAssumedWorkspace(unittest.TestCase):
    """Security review of agent-assumed-questions slice B: the merge rule's
    ticket folder is ambiguous or refused, never "no folder"."""

    def test_one_folder_none_and_refusals(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(os.path.realpath(tmp))
            ws = orchestration.assumed_workspace
            self.assertEqual(ws('TEST-7', (str(root), '')), (None, False))
            one = root / 'TEST-7--fix-thing'
            one.mkdir()
            # The same folder from both roots counts once.
            self.assertEqual(ws('TEST-7', (str(root), str(root))),
                             (str(one), False))
            (root / 'sub').mkdir()
            (root / 'sub' / 'test-7--other').mkdir()
            self.assertEqual(ws('TEST-7', (str(root), '')), (None, True))
            (root / 'sub' / 'test-7--other').rmdir()
            # A link as the only name, and another slug.
            one.rmdir()
            (root / 'elsewhere').mkdir()
            one.symlink_to(root / 'elsewhere')
            self.assertEqual(ws('TEST-7', (str(root), '')), (None, True))
            one.unlink()
            (root / 'TEST-7--Fix_thing').mkdir()
            self.assertEqual(ws('TEST-7', (str(root), '')), (None, True))
            self.assertEqual(ws('TEST-7;x', (str(root), '')), (None, True))

    def test_a_bad_configured_root_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'repos' / 'TEST-7--fix-thing').mkdir(parents=True)
            ws = orchestration.assumed_workspace
            # Missing, and a file where the root should be.
            self.assertEqual(ws('TEST-7', (str(root / 'missing'), '')),
                             (None, True))
            (root / 'file').write_text('x')
            self.assertEqual(ws('TEST-7', ('', str(root / 'file'))),
                             (None, True))
            # A root under a folder nobody may search.
            (root / 'locked' / 'repos').mkdir(parents=True)
            (root / 'locked').chmod(0)
            try:
                self.assertEqual(
                    ws('TEST-7', (str(root / 'repos'),
                                  str(root / 'locked' / 'repos'))),
                    (None, True))
            finally:
                (root / 'locked').chmod(0o755)
            # Empty roots are not configured: skipped.
            self.assertEqual(ws('TEST-7', ('', str(root / 'repos'))),
                             (str(root / 'repos' / 'TEST-7--fix-thing'),
                              False))

    def test_a_refused_folder_blocks_the_merge(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / 'TEST-7--a').mkdir()
            (Path(tmp) / 'TEST-7--b').mkdir()
            log = Path(tmp) / 'TEST-7-pipeline.log'
            log.write_text('x|META|autonomy|info|auto\n')
            with mock.patch.object(orchestration, 'assumed_ac_changed') as run:
                inputs = orchestration.gather_merge_inputs(
                    {'tid': 'TEST-7', 'LOG_FILE': str(log),
                     'REPOS_ROOT': tmp, 'autonomy': 'auto',
                     'complexity': 'simple', 'integration_branch': '',
                     'merge_policy': ''})
            run.assert_not_called()
            self.assertIsNone(inputs.assumed)


class TestEpicChildGuards(unittest.TestCase):
    """The epic-child rule's GitHub guards (security review of slice 1): a
    fork's pull request, a head that moved after the rule judged it, and
    CI that did not pass never merge. One epic row (complex, Hard, Merge
    Policy manual), with the one thing changed."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = self.tmp.name
        self.log = Path(root) / 'TEST-7-pipeline.log'
        self.log.write_text('\n'.join(_merge_rule.log_lines(
            'auto', 'Hard', target='epic')) + '\n')
        _merge_rule.write_epic_manifest(root)
        self.ctx = {'tid': 'TEST-7', 'LOG_FILE': str(self.log),
                    'REPOS_ROOT': root, 'autonomy': 'auto',
                    'complexity': 'complex', 'integration_branch': '',
                    'merge_policy': 'manual'}
        self.view = json.loads(_merge_rule.epic_pr_view('', []))
        self.head_now = _merge_rule.SHA
        self.checks = (0, '[{"name":"ci","state":"SUCCESS","bucket":"pass"}]',
                       '')
        self.calls = []
        real_gh, real_run = orchestration._gh, orchestration._helper.run_helper

        def fake_gh(args, timeout, env=None):
            self.calls.append(args)
            if args[:2] == ['pr', 'view'] and '--jq' in args:
                # The fresh read of head and base right before the merge.
                return (f'{self.view.get("headRefOid")} '
                        f'{self.view.get("baseRefName")}')
            if args[:2] == ['pr', 'view']:
                return json.dumps(self.view)
            if args[:2] == ['repo', 'view']:
                return _merge_rule.epic_repo_view('')
            if args[:2] == ['pr', 'merge']:
                # GitHub's --match-head-commit: the head must not have moved.
                if '--match-head-commit' not in args:
                    return ''
                sha = args[args.index('--match-head-commit') + 1]
                return '' if sha == self.head_now else None
            return ''

        def fake_run(helper_id, args, **kw):
            if helper_id == 'gh' and args[1:3] == ['pr', 'checks']:
                self.calls.append(args[1:])
                rc, out, err = self.checks
                return subprocess.CompletedProcess(args, rc, out, err)
            return real_run(helper_id, args, **kw)

        orchestration._gh = fake_gh
        orchestration._helper.run_helper = fake_run
        self.addCleanup(setattr, orchestration, '_gh', real_gh)
        self.addCleanup(setattr, orchestration._helper, 'run_helper',
                        real_run)

    def _run(self):
        result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                              self.ctx,
                                              lib_dir=TICKET_AUTO_LIB)
        return result, self.log.read_text()

    def _merges(self):
        return [a for a in self.calls if a[:2] == ['pr', 'merge']]

    def test_the_row_itself_merges(self):
        result, text = self._run()
        self.assertEqual(result.status, orchestration.OK, text)
        self.assertEqual(len(self._merges()), 1)
        view = [a for a in self.calls if a[:2] == ['pr', 'view']][0]
        self.assertIn('isCrossRepository',
                      view[view.index('--json') + 1])
        self.assertIn('headRefOid', view[view.index('--json') + 1])

    def test_a_fork_pull_request_never_merges(self):
        for cross in (True, None):
            with self.subTest(cross=cross):
                del self.calls[:]
                self.view['isCrossRepository'] = cross
                if cross is None:
                    del self.view['isCrossRepository']
                result, text = self._run()
                self.assertEqual(self._merges(), [])
                # The old rule decides: Merge Policy manual.
                self.assertIn('|META|pr-auto-merge|skip|MERGE_AUTHORIZATION',
                              text)
                self.assertNotIn('|META|merge-rule|info|', text)

    def test_no_head_commit_never_merges_under_the_rule(self):
        del self.view['headRefOid']
        _result, text = self._run()
        self.assertEqual(self._merges(), [])
        self.assertIn('MERGE_AUTHORIZATION', text)

    def test_a_head_that_moved_is_not_merged(self):
        self.head_now = '2' * 40
        result, text = self._run()
        self.assertEqual(result.status, orchestration.FAILED, text)
        self.assertEqual(self._merges()[0][-2:],
                         ['--match-head-commit', _merge_rule.SHA])
        self.assertNotIn('|META|pr-auto-merge|done|', text)
        self.assertNotIn('|META|merge-rule|info|', text)

    def test_the_epic_merge_has_no_auto_flag(self):
        # CI was read green for the judged commit, so the call merges now
        # or fails: `--auto` would only arm a later merge.
        self._run()
        self.assertEqual(len(self._merges()), 1)
        self.assertNotIn('--auto', self._merges()[0])

    def test_a_blocked_merge_decision_never_merges(self):
        with open(self.log, 'a') as fh:
            fh.write('2026-10-01T00:00:03Z|PR-REVIEW|merge-decision|done|'
                     'blocked: conflict markers\n')
        result, text = self._run()
        self.assertEqual(self._merges(), [])
        self.assertEqual(result.status, orchestration.SKIPPED, text)
        self.assertIn('|META|pr-auto-merge|skip|EPIC_MERGE_BLOCKED: ', text)

    def test_a_later_unblocked_merge_decision_merges(self):
        with open(self.log, 'a') as fh:
            fh.write('2026-10-01T00:00:03Z|PR-REVIEW|merge-decision|done|'
                     'blocked: conflict markers\n'
                     '2026-10-01T00:00:04Z|PR-REVIEW|merge-decision|done|'
                     'deferred: epic child\n')
        result, text = self._run()
        self.assertEqual(result.status, orchestration.OK, text)
        self.assertEqual(len(self._merges()), 1)

    def test_red_ci_never_merges(self):
        self.checks = (1, '[{"name":"ci","state":"FAILURE","bucket":"fail"},'
                          '{"name":"lint","state":"SUCCESS",'
                          '"bucket":"pass"}]', '')
        result, text = self._run()
        self.assertEqual(self._merges(), [])
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertIn('|META|pr-auto-merge|skip|EPIC_CHECKS_FAILED: PR 12 '
                      'its checks did not pass', text)

    def test_running_or_unreadable_ci_waits(self):
        for checks in ((8, '[{"name":"ci","state":"PENDING",'
                           '"bucket":"pending"}]', ''),
                       (1, '', 'HTTP 502'),
                       (0, 'not json', '')):
            with self.subTest(checks=checks):
                del self.calls[:]
                self.checks = checks
                result, text = self._run()
                self.assertEqual(self._merges(), [])
                self.assertEqual(result.code, orchestration.MERGE_SET_OPEN)
                self.assertIn('|META|pr-auto-merge|skip|MERGE_SET_OPEN: ',
                              text)

    def test_no_checks_at_all_is_not_a_failure(self):
        self.checks = (1, '', "no checks reported on the 'feat' branch")
        result, text = self._run()
        self.assertEqual(result.status, orchestration.OK, text)
        self.assertEqual(len(self._merges()), 1)

    def test_a_ticket_outside_an_epic_reads_checks_and_pins(self):
        # merge-at-reviewed-commit (D5): a pull request into the base
        # branch also has its checks read, and its merge is pinned to the
        # reviewed commit with no --auto. No default-branch read.
        Path(self.tmp.name, '.ticket-auto').rename(
            Path(self.tmp.name, 'gone'))
        self.ctx.update(merge_policy='', complexity='simple')
        self.log.write_text('\n'.join(_merge_rule.log_lines(
            'auto', 'Smooth')) + '\n')
        self.view.update(baseRefName='main')
        result, text = self._run()
        self.assertEqual(result.status, orchestration.OK, text)
        self.assertEqual(self._merges(),
                         [['pr', 'merge', '12', '--squash',
                           '--match-head-commit', _merge_rule.SHA]])
        self.assertTrue([a for a in self.calls if a[:2] == ['pr', 'checks']])
        self.assertFalse([a for a in self.calls if a[:2] == ['repo', 'view']])

    def test_a_base_change_before_the_merge_is_rereview(self):
        # The fresh read right before the merge (_still_bound): a base
        # changed after the judgement is REVIEWED_BASE_MOVED, no merge. A
        # name that is not a plain ref is logged as `(invalid)`.
        real_gh = orchestration._gh

        def moved(args, timeout, env=None):
            if args[:2] == ['pr', 'view'] and '--jq' in args:
                self.calls.append(args)
                return f'{_merge_rule.SHA} x|META|pr-merged|info|y'
            return real_gh(args, timeout, env)
        orchestration._gh = moved
        result, text = self._run()
        self.assertEqual(self._merges(), [])
        self.assertEqual(result.code, orchestration.REVIEWED_BASE_MOVED)
        self.assertIn('|META|pr-auto-merge|skip|REVIEWED_BASE_MOVED: PR 12 '
                      'base (invalid) is not the reviewed base epic/demo',
                      text)
        self.assertNotIn('pr-merged', text)


class _ControlStub:
    """fleetd's recorder as the merge sees it (slice 5): `merge_facts`
    gives `facts` (None: the ledger is not read yet); `verify_for_use`
    answers `verified` for a pair in `facts['prs_verified']`. `held`: the
    epic's Branch Directive changed and waits for a person (slice 6b-B2)."""

    def __init__(self, facts, held=False):
        self.facts = facts
        self.checked = []
        self.held = held

    def merge_facts(self, tid):
        return self.facts

    def directive_merge_pending(self, tid):
        return ('EPIC-1', 1) if self.held else None

    def verify_for_use(self, tid, repo, number, timeout=30,
                       inactive_ok=False):
        self.checked.append((tid, repo, number))
        if self.facts and (repo, number) in self.facts['prs_verified']:
            return orchestration.PR_VERIFIED, None
        return orchestration.PR_UNVERIFIED, None


CONTROL_TABLE = MERGE_RULE_TABLE.parent / 'table-control.tsv'
PR_CREATED_12 = ('2026-10-01T00:00:00Z|META|pr-created|info|{"pr":12,'
                 '"url":"https://github.com/acme/app/pull/12",'
                 '"repo":"acme/app"}')


class TestMergeRuleControlParity(unittest.TestCase):
    """`table-control.tsv` (slice 5, design D9), fleetd's half: every row
    as the table says, with fleetd's facts in the merge's ctx. The bash half
    is `test_merge_rule_control_table_both_bash_paths`."""

    def _rows(self):
        out = []
        for line in CONTROL_TABLE.read_text().splitlines():
            if not line or line.startswith('#'):
                continue
            cells = ['' if c == '-' else c for c in line.split('\t')]
            # Slice 6b-D columns 10-13 (env Merge Policy, directive state,
            # control Merge Policy, confirmed), round R's column 14 (the
            # ticket's current epic) and merge-at-reviewed-commit's column
            # 15 (fleetd's reviewed fact) and 16 (the environment in fleetd's
            # branch record) may be left out.
            cells += [''] * (16 - len(cells))
            out.append(cells)
        return out

    def test_run_auto_merge_answers_every_control_row(self):
        rows = self._rows()
        self.assertGreaterEqual(len(rows), 12)
        real_gh = orchestration._gh
        calls = []

        def fake_gh(args, timeout, env=None):
            calls.append(args)
            if args[:2] == ['pr', 'view'] and '--jq' in args:
                # The fresh read of head and base right before the merge.
                return f'{_merge_rule.SHA} main'
            if args[:2] == ['pr', 'view']:
                # With control facts the live read also asks the base, the
                # head commit and whether the pull request is from another
                # repository.
                self.assertIn('baseRefName,headRefOid,isCrossRepository,'
                              'mergedAt', args[args.index('--json') + 1])
                return json.dumps({'headRefName': 'feat', 'state': 'OPEN',
                                   'baseRefName': 'main',
                                   'headRefOid': _merge_rule.SHA,
                                   'isCrossRepository': False})
            return ''

        def fake_run(helper_id, args, **kw):
            if helper_id == 'gh' and args[1:3] == ['pr', 'checks']:
                return subprocess.CompletedProcess(args, 0, '[]', '')
            return real_run(helper_id, args, **kw)

        # fleetd's reviewed fact per column 15 value.
        facts_reviewed = {
            '': [['acme/app', 12, _merge_rule.SHA, 'main']],
            'log-other': [['acme/app', 12, _merge_rule.SHA, 'main']],
            'fact-other': [['acme/app', 12, _merge_rule.OTHER_SHA, 'main']],
            'fact-stale': [['acme/app', 12, 'stale']],
            'fact-absent': []}
        real_run = orchestration._helper.run_helper
        orchestration._gh = fake_gh
        orchestration._helper.run_helper = fake_run
        try:
            for (score, req, logmode, outcome, cmode, cclass, couts, cprs,
                 want, envmp, dstate, cmp, conf, cur, rvw, cenv) in rows:
                with self.subTest(score=score, requested=req, log=logmode,
                                  outcome=outcome, control=(cmode, cclass,
                                                            couts, cprs),
                                  directive=(envmp, dstate, cmp, conf,
                                             cur), reviewed=rvw,
                                  env=cenv), \
                        tempfile.TemporaryDirectory() as tmp:
                    del calls[:]
                    log = Path(tmp) / 'TEST-7-pipeline.log'
                    lines = _merge_rule.log_lines(
                        logmode, outcome,
                        reviewed='moved' if rvw == 'log-other' else 'match')
                    lines.insert(0, PR_CREATED_12)
                    log.write_text('\n'.join(lines) + '\n')
                    stub = _ControlStub(None if cprs == 'unavailable' else {
                        'mode': cmode, 'class': cclass,
                        'outcomes': [o for o in couts.split(',') if o],
                        'branch': {'ticket': 'feat', 'base': 'main',
                                   'integration': ''},
                        'branch_ext': {'env': cenv, 'source': 'default'},
                        'prs_verified': ([('acme/app', 12)] if cprs == 'in'
                                         else [('acme/app', 99)]),
                        'pr_settled': {},
                        'reviewed': facts_reviewed[rvw]})
                    if dstate and stub.facts is not None:
                        stub.facts['directive'] = {
                            'state': dstate, 'merge_policy': cmp,
                            'uat_policy': '', 'integration': '',
                            'confirmed': conf == '1', 'epic': 'EPIC-1',
                            'parent': {'same': 'EPIC-1',
                                       'other': 'EPIC-2'}.get(cur, '')}
                    if cprs == 'unavailable':
                        stub.facts = None  # the ledger is not read yet
                    ctx = {'tid': 'TEST-7', 'LOG_FILE': str(log),
                           'autonomy': req, 'complexity': score,
                           'integration_branch': '', 'merge_policy': envmp,
                           'control_facts': stub}
                    result = orchestration.run_auto_merge(
                        {'kind': 'auto_merge'}, ctx, lib_dir=TICKET_AUTO_LIB)
                    merges = [a for a in calls if a[:2] == ['pr', 'merge']]
                    self.assertEqual(bool(merges), want == 'yes',
                                     log.read_text())
                    if want == 'rereview':
                        self.assertIn(result.code,
                                      orchestration.REVIEWED_REREVIEW_CODES)
                    if cenv:
                        self.assertIn(orchestration.ENV_TICKET_REASON.format(
                            env=cenv), log.read_text())
                    # Nothing merges with the old warn line (task 6.8).
                    self.assertNotIn('reviewed-commit-unrecorded',
                                     log.read_text())
                    if cprs == 'out' and want == 'no':
                        self.assertIn('|META|pr-auto-merge|skip|'
                                      'PR_UNVERIFIED: PR 12 ',
                                      log.read_text())
                    if cprs == 'unavailable':
                        # fleetd's half of CONTROL_FACTS_STATE=unavailable:
                        # the ledger is not read yet, so the merge waits.
                        self.assertIn('|META|pr-auto-merge|skip|'
                                      "PR_UNVERIFIED: PR 12: fleetd's facts "
                                      'are not read yet', log.read_text())
        finally:
            orchestration._gh = real_gh
            orchestration._helper.run_helper = real_run


class TestControlDirectiveMerge(unittest.TestCase):
    """Slice 6b-D (decision 3.11): the control Merge Policy counts only for
    the state `verified` and a value fleetd can write; anything else leaves
    today's value (the bash twin empties a bad value and reads `none`)."""

    def test_only_a_verified_known_merge_policy_counts(self):
        cdm = orchestration._control_directive_merge
        no = (False, '', False)
        cases = (
            (None, no), ({}, no), ('verified', no),
            ({'state': 'unverified', 'merge_policy': 'manual'}, no),
            ({'state': 'none', 'merge_policy': 'manual'}, no),
            ({'state': 'verified', 'merge_policy': 'yolo'}, no),
            ({'state': 'verified', 'merge_policy': 5}, no),
            ({'state': 'verified', 'merge_policy': ''}, (True, '', False)),
            ({'state': 'verified', 'merge_policy': 'manual'},
             (True, 'manual', False)),
            ({'state': 'verified', 'merge_policy': 'on-all-children-done'},
             (True, 'on-all-children-done', False)),
            ({'state': 'verified', 'merge_policy': '', 'confirmed': True},
             (True, '', True)),
            ({'state': 'verified', 'merge_policy': '', 'confirmed': 1},
             (True, '', False)),
        )
        for value, want in cases:
            with self.subTest(value=value):
                self.assertEqual(cdm(value), want)

    def test_unconfirmed_is_the_stricter_confirmed_is_control(self):
        """Review of 6b-D (D-S1): before a person's confirm the control
        Merge Policy is never looser than today's; after it, it applies
        (D9)."""
        cmp = orchestration.control_merge_policy
        oacd = 'on-all-children-done'
        cases = (
            ('manual', '', False, 'manual'),
            ('manual', oacd, False, 'manual'),
            (oacd, 'manual', False, 'manual'),
            ('', oacd, False, oacd),
            ('', '', False, ''),
            ('odd', '', False, 'odd'),
            ('odd', 'manual', False, 'odd'),
            ('manual', '', True, ''),
            ('manual', oacd, True, oacd),
            ('', 'manual', True, 'manual'),
        )
        for today, control, confirmed, want in cases:
            with self.subTest(today=today, control=control,
                              confirmed=confirmed):
                self.assertEqual(cmp(today, control, confirmed), want)

    def test_r_s1_a_confirm_counts_for_its_own_epic_only(self):
        """Round R (R-S1): `confirmed` counts only when the ticket's parent
        as fleetd knows it is the confirmed epic, or none (lost); a dict
        without `parent` is the link's own."""
        cdm = orchestration._control_directive_merge
        base = {'state': 'verified', 'merge_policy': '', 'confirmed': True,
                'epic': 'E-1'}
        for parent, want in (('E-1', True), ('', True), (None, True),
                             ('E-2', False), (5, False)):
            with self.subTest(parent=parent):
                d = dict(base, parent=parent)
                self.assertEqual(cdm(d), (True, '', want))
        self.assertEqual(cdm(base), (True, '', True))


class TestComplexMergeOutcomeLabels(unittest.TestCase):
    """An agent can append to the log: a trailing Smooth must not hide an
    earlier Rough or Hard from the complex-ticket merge rule."""

    def _log(self, tmp, *labels):
        log = Path(tmp) / 'TEST-7-pipeline.log'
        lines = ['2026-10-01T00:00:00Z|META|autonomy|info|auto']
        lines += [f'2026-10-01T00:00:01Z|META|outcome-label|info|{label}'
                  for label in labels]
        log.write_text('\n'.join(lines) + '\n')
        return str(log)

    def test_every_label_must_be_smooth(self):
        cases = (
            (('Smooth',), True),
            (('Smooth', 'Smooth'), True),
            (('Rough', 'Smooth'), False),
            (('Hard', 'Smooth'), False),
            (('Smooth', 'Rough'), False),
            (('Smoothish', 'Smooth'), False),
            (('', 'Smooth'), False),
            (('Smooth|x', 'Smooth'), False),
            ((), False),
        )
        with tempfile.TemporaryDirectory() as tmp:
            for labels, want in cases:
                with self.subTest(labels=labels):
                    log = self._log(tmp, *labels)
                    self.assertEqual(
                        orchestration.merge_outcome_all_smooth(log), want)
                    self.assertEqual(
                        orchestration.merge_complex_allowed(
                            'auto', log, lib_dir=TICKET_AUTO_LIB), want)
            self.assertFalse(orchestration.merge_outcome_all_smooth(
                str(Path(tmp) / 'missing.log')))
            self.assertFalse(orchestration.merge_outcome_all_smooth(''))

    def test_the_latest_label_is_still_what_the_simple_rule_reads(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = self._log(tmp, 'Rough', 'Smooth')
            self.assertEqual(orchestration.merge_outcome_label(log), 'Smooth')


class TestOutcomeLabelIsReadAsBashReadsIt(unittest.TestCase):
    """The merge rule's outcome label is the message as written: a label
    with a blank, a tab or a CR around it is not `Smooth`, in fleetd as in
    `auto-merge.sh` (`merge_outcome_label`, compared with `Smooth` byte for
    byte).
    Each log is read by both and the two answers must be equal."""

    # (the bytes after `|META|outcome-label|info|` up to the line's newline, Smooth or not)
    CASES = (
        (b'Smooth', True),
        (b'Smooth ', False),
        (b' Smooth', False),
        (b'Smooth\t', False),
        (b'Smooth\r', False),             # a CRLF line end
        (b'Smooth\x0cx', False),          # a form feed is no line end
        (b'Smooth\xe2\x80\xa8x', False),  # nor is U+2028
        (b'Smooth\rx', False),            # nor a bare CR
        (b'Smooth|x', False),
        (b'Rough', False),
        (b'', False),
    )

    def _bash(self, log):
        proc = subprocess.run(
            ['bash', '-c', 'source "$1" && out=$(merge_outcome_label "$2") '
             '&& printf %s "$out"', 'bash',
             str(TICKET_AUTO_LIB / 'branch-resolve.sh'), str(log)],
            capture_output=True, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def _inputs(self, tmp, log):
        with mock.patch.object(orchestration, 'assumed_ac_changed'):
            return orchestration.gather_merge_inputs(
                {'tid': 'TEST-7', 'LOG_FILE': str(log), 'REPOS_ROOT': tmp,
                 'autonomy': 'auto', 'complexity': 'simple',
                 'integration_branch': '', 'merge_policy': ''},
                lib_dir=TICKET_AUTO_LIB)

    def test_the_label_is_the_message_as_written(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'TEST-7-pipeline.log'
            for label, smooth in self.CASES:
                with self.subTest(label=label):
                    log.write_bytes(
                        b'2026-10-01T00:00:00Z|META|autonomy|info|auto\n'
                        b'2026-10-01T00:00:01Z|META|outcome-label|info|'
                        + label + b'\n'
                        b'2026-10-01T00:00:02Z|PR-REVIEW|checkout-pr|done|'
                        b'#12\n')
                    bash = self._bash(log)
                    self.assertEqual(bash, label)
                    inputs = self._inputs(tmp, log)
                    self.assertEqual(inputs.outcome.encode(), bash)
                    self.assertEqual(inputs.outcome == orchestration.SMOOTH,
                                     smooth)
                    skip = orchestration._policy_class_outcome_skip(inputs)
                    if smooth:
                        self.assertIsNone(skip)
                    else:
                        self.assertEqual(skip.action, 'skip')

    # A log with a NUL byte or a byte that is not UTF-8. `grep` in
    # `merge_outcome_label` prints no line of a file with a NUL in it, and no
    # label line with a bad byte in a UTF-8 locale; where the bad byte is
    # on another line it still reads the label. fleetd reads no label from
    # any of them: never `Smooth` where bash reads none.
    # (the log's bytes, what bash reads: b'' or None for "not pinned")
    BAD_BYTE_LOGS = (
        (b'a|META|outcome-label|info|Smooth\x00\n', b''),
        (b'a|META|x|info|a\x00b\nb|META|outcome-label|info|Smooth\n', b''),
        (b'a|META|outcome-label|info|Smooth\nb|META|x|info|a\x00b\n', b''),
        (b'a|META|outcome-label|info|Smooth\xff\n', None),
        (b'a|META|x|info|a\xffb\nb|META|outcome-label|info|Smooth\n', None),
        (b'a|META|outcome-label|info|Smooth\nb|META|x|info|\xc3\n', None),
    )

    def test_a_log_with_a_nul_or_a_byte_that_is_not_utf8_has_no_label(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'TEST-7-pipeline.log'
            for data, bash_reads in self.BAD_BYTE_LOGS:
                with self.subTest(data=data):
                    log.write_bytes(
                        data + b'c|PR-REVIEW|checkout-pr|done|#12\n')
                    bash = self._bash(log)
                    if bash_reads is not None:
                        self.assertEqual(bash, bash_reads)
                    inputs = self._inputs(tmp, log)
                    self.assertEqual(inputs.outcome, '')
                    self.assertIn(bash, (b'', b'Smooth', b'Smooth\xff'))
                    skip = orchestration._policy_class_outcome_skip(inputs)
                    self.assertEqual(skip.action, 'skip')
                    self.assertEqual(skip.code,
                                     orchestration.MERGE_INPUT_MISSING)

    def test_a_line_that_only_quotes_a_label_is_no_label(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'TEST-7-pipeline.log'
            log.write_bytes(
                b'a|META|outcome-label|info|Rough\n'
                b'b|IMPLEMENT|note|info|copied |META|outcome-label|info|'
                b'Smooth\n')
            self.assertEqual(self._bash(log), b'Rough')
            self.assertEqual(self._inputs(tmp, log).outcome, 'Rough')

    def test_a_last_line_with_no_newline_is_read(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'TEST-7-pipeline.log'
            log.write_bytes(b'a|META|outcome-label|info|Rough\n'
                            b'b|META|outcome-label|info|Smooth')
            self.assertEqual(self._bash(log), b'Smooth')
            self.assertEqual(self._inputs(tmp, log).outcome, 'Smooth')


class TestLastLogMsg(unittest.TestCase):

    def test_a_message_containing_a_pipe_is_not_truncated(self):
        # The pipeline log's oldest sharp edge: `cut -f5` drops everything
        # after a pipe in the message.
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'x.log'
            log.write_text('2026-09-03T10:00:00Z|META|m|info|a|b|c\n')
            self.assertEqual(
                orchestration._last_log_msg(log, '|META|m|info|'), 'a|b|c')

    def test_a_missing_file_is_empty_not_an_error(self):
        self.assertEqual(orchestration._last_log_msg('/nope/x.log', 'y'), '')


class TestEnvItem(unittest.TestCase):

    def test_placeholders_resolve_into_the_spawn_context(self):
        ctx = {'tid': 'CRE-3'}
        result = orchestration.run_env(
            {'kind': 'env', 'export': 'CLAUDE_LOG_FILE',
             'value': './logs/{TICKET-ID}-verify-$(date +%s).log'},
            ctx)
        self.assertEqual(result.status, orchestration.OK)
        value = ctx['env']['CLAUDE_LOG_FILE']
        self.assertIn('CRE-3', value)
        self.assertNotIn('$(date', value)

    def test_the_value_lands_in_ctx_not_in_fleetds_own_environment(self):
        # fleetd supervises many tickets at once; a per-ticket value in the
        # daemon's env would leak across them.
        import os
        ctx = {'tid': 'CRE-4'}
        orchestration.run_env({'kind': 'env', 'export': 'CLAUDE_LOG_FILE',
                               'value': '/tmp/x.log'}, ctx)
        self.assertEqual(ctx['env']['CLAUDE_LOG_FILE'], '/tmp/x.log')
        self.assertNotEqual(os.environ.get('CLAUDE_LOG_FILE'), '/tmp/x.log')

    def test_an_unnamed_variable_is_a_failure(self):
        self.assertEqual(
            orchestration.run_env({'kind': 'env', 'value': 'x'},
                                  {'tid': 'X'}).status,
            orchestration.FAILED)


class TestBashAndFlowItems(unittest.TestCase):

    def test_a_missing_script_is_reported_with_its_path(self):
        with tempfile.TemporaryDirectory() as empty:
            result = orchestration.run_bash_item(
                {'kind': 'bash', 'script': 'nope.sh'}, {'tid': 'CRE-5'},
                lib_dir=empty)
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertIn('nope.sh', result.detail)

    def test_a_real_script_runs_against_the_real_lib(self):
        # return-completeness-check.sh over a ticket with no workspace exits
        # non-zero; what is under test is that it was reached and its code
        # captured, not the check's own verdict.
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'return-completeness-check.sh',
             'enforcement': 'warn-only'},
            {'tid': 'CRE-NONEXISTENT'}, lib_dir=TICKET_AUTO_LIB)
        self.assertIsNotNone(result.exit_code)
        self.assertFalse(result.blocking)

    def test_ctx_cwd_is_the_scripts_working_directory(self):
        # GitHub #912: plan-commit.sh resolves the ticket's change dir from
        # the tickets root, which fleetd's own cwd is not.
        import os
        with tempfile.TemporaryDirectory() as lib, \
                tempfile.TemporaryDirectory() as root:
            (Path(lib) / 'pwd.sh').write_text('pwd >"$2"\n')
            out = Path(lib) / 'out'
            result = orchestration.run_bash_item(
                {'kind': 'bash', 'script': 'pwd.sh', 'args': [str(out)]},
                {'tid': 'CRE-5', 'cwd': root}, lib_dir=lib)
            self.assertEqual(result.status, orchestration.OK)
            self.assertEqual(os.path.realpath(out.read_text().strip()),
                             os.path.realpath(root))

    def test_step_2_5_declares_the_plan_commit_before_the_gate(self):
        from fleetd import phase_dispatch
        table = phase_dispatch.DispatchTable.load()
        items = orchestration.orchestration_items(table, 'STEP_2_5',
                                                  'pre_dispatch')
        self.assertEqual([i.get('script') for i in items], ['plan-commit.sh'])
        self.assertFalse(orchestration._is_blocking(items[0]))
        # STEP_3 is the gate's alias and must commit the same way.
        self.assertEqual(
            orchestration.orchestration_items(table, 'STEP_3', 'pre_dispatch'),
            items)

    def test_a_flow_trigger_with_no_name_fails(self):
        result = orchestration.run_flow_trigger({'kind': 'flow_trigger'},
                                                {'tid': 'CRE-5'})
        self.assertEqual(result.status, orchestration.FAILED)

    def test_nonzero_exit_respects_the_items_own_blocking_declaration(self):
        # tracker-flow-projection-cutover: flow.sh no longer exits 7 for any
        # reason (the tracker assertion it reported no longer exists), so a
        # non-zero exit is a plain failure — the item's own on_failure
        # declaration governs whether it blocks, with no special-cased
        # force-blocking exit code left to override it.
        import subprocess as sp
        real = sp.run

        def fake(args, **kw):
            return sp.CompletedProcess(args, 1, 'FLOW_RC=1\n', '')

        with tempfile.TemporaryDirectory() as tmp:
            flow_dir = Path(tmp) / 'skills' / 'ticket-flow'
            flow_dir.mkdir(parents=True)
            (flow_dir / 'flow.sh').write_text('#!/usr/bin/env bash\nexit 1\n')
            lib = Path(tmp) / 'lib'
            lib.mkdir()
            (lib / 'flow-run.sh').write_text('#!/usr/bin/env bash\n')
            real = orchestration._run_script
            orchestration._run_script = (
                lambda args, timeout, env, cwd=None: fake(args))
            try:
                result = orchestration.run_flow_trigger(
                    {'kind': 'flow_trigger', 'trigger': 'implement-complete',
                     'on_failure': 'log_and_continue'},
                    {'tid': 'CRE-5'}, lib_dir=lib)
            finally:
                orchestration._run_script = real
        self.assertFalse(result.blocking)
        self.assertEqual(result.status, orchestration.FAILED)

    def test_trigger_data_reaches_flow_sh_as_data_flags(self):
        # Review QA-5: data used to be appended as a bare `key=value`
        # positional, which flow.sh ignored, so the trigger silently ran with
        # its defaults (complexity=simple, outcome=Smooth). flow.sh only reads
        # trigger data from `--data key=value`.
        import subprocess as sp
        real = sp.run
        seen = {}

        def fake(args, **kw):
            seen['args'] = list(args)
            return sp.CompletedProcess(args, 0, 'FLOW_RC=0\n', '')

        with tempfile.TemporaryDirectory() as tmp:
            flow_dir = Path(tmp) / 'skills' / 'ticket-flow'
            flow_dir.mkdir(parents=True)
            (flow_dir / 'flow.sh').write_text('#!/usr/bin/env bash\nexit 0\n')
            lib = Path(tmp) / 'lib'
            lib.mkdir()
            (lib / 'flow-run.sh').write_text('#!/usr/bin/env bash\n')
            real = orchestration._run_script
            orchestration._run_script = (
                lambda args, timeout, env, cwd=None: fake(args))
            try:
                result = orchestration.run_flow_trigger(
                    {'kind': 'flow_trigger', 'trigger': 'implement-outcome',
                     'data': {'outcome': 'Hard'}},
                    {'tid': 'CRE-5'}, lib_dir=lib)
            finally:
                orchestration._run_script = real
        self.assertEqual(result.status, orchestration.OK)
        self.assertEqual(seen['args'][-4:],
                         ['CRE-5', 'implement-outcome', '--data', 'outcome=Hard'])


class TestFinalizeTerminal(unittest.TestCase):
    """`orchestration.finalize_terminal` — task 10.1.5, design.md D22.

    Fake `worktree`/`finalize` runners stand in for the real bash scripts:
    what is under test is the branching and ordering (gate-stop line first,
    worktree release ONLY on a clean exit, finalize called either way), not
    `pipeline-finalize.sh`'s or `worktree.sh`'s own behaviour — those have no
    dedicated coverage yet and are out of this subtask's scope.
    """

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)
        self.calls = []
        self.runners = {
            'worktree': self._fake_runner('worktree'),
            'finalize': self._fake_runner('finalize'),
        }

    def _fake_runner(self, kind):
        def _runner(item, ctx, lib_dir=None):
            self.calls.append((kind, dict(ctx)))
            return orchestration.StepResult(kind, orchestration.OK, kind,
                                            False, 0)
        return _runner

    def test_a_clean_exit_releases_the_worktree_before_finalizing(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = str(Path(tmp) / 'CRE-1-pipeline.log')
            Path(log_file).write_text('')
            results = orchestration.finalize_terminal(
                self.table, 'CRE-1', 0, '', log_file, runners=self.runners)
            log_contents = Path(log_file).read_text()
        self.assertEqual([c[0] for c in self.calls], ['worktree', 'finalize'])
        self.assertEqual(len(results), 2)
        self.assertEqual(log_contents, '')

    def test_a_gate_stop_terminal_writes_the_line_and_skips_the_worktree(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = str(Path(tmp) / 'CRE-2-pipeline.log')
            Path(log_file).write_text('')
            orchestration.finalize_terminal(
                self.table, 'CRE-2', 1, 'VERIFY_EXHAUSTED', log_file,
                runners=self.runners)
            log_contents = Path(log_file).read_text()
        self.assertEqual([c[0] for c in self.calls], ['finalize'])
        self.assertIn('|META|gate-stop|fail|VERIFY_EXHAUSTED', log_contents)

    def test_a_block_verdict_terminal_has_no_code_but_still_finalizes(self):
        # STEP_4_6's ❌ BLOCK verdict is a gate-stop with no named code
        # (SKILL.md never assigns one) — next_step returns gate_stop_code=''.
        with tempfile.TemporaryDirectory() as tmp:
            log_file = str(Path(tmp) / 'CRE-3-pipeline.log')
            Path(log_file).write_text('')
            orchestration.finalize_terminal(
                self.table, 'CRE-3', 1, '', log_file, runners=self.runners)
            log_contents = Path(log_file).read_text()
        self.assertEqual([c[0] for c in self.calls], ['finalize'])
        self.assertEqual(log_contents, '')

    def test_ctx_carries_tid_exit_code_and_log_file_to_every_runner(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = str(Path(tmp) / 'CRE-4-pipeline.log')
            Path(log_file).write_text('')
            orchestration.finalize_terminal(
                self.table, 'CRE-4', 0, '', log_file, runners=self.runners)
        for _, ctx in self.calls:
            self.assertEqual(ctx['tid'], 'CRE-4')
            self.assertEqual(ctx['exit_code'], 0)
            self.assertEqual(ctx['LOG_FILE'], log_file)


if __name__ == '__main__':
    unittest.main()
