"""Plan review (STEP_2_2) dispatched by the supervisor (phase-dispatch-complete,
design D8).

The supervisor runs the real `ticket-auto-pipeline/lib/plan-review.sh` over a
scratch tickets root. `spawn_phase` is replaced: no worker is forked and no
model runs. The reviewer's result file and its return text are written by the
test, the way the review agent writes them.
"""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests.test_plan_review_steps import (  # noqa: E402
    LIB, TABLE_PATH, TID, Workspace)


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Case(unittest.TestCase):

    complexity = 'complex'

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.ws = Workspace(tempfile.mkdtemp(dir=self._tmp.name),
                            self.complexity)
        self.state_dir = self.ws.root / 'logs'
        self.log = str(self.ws.log)
        env = mock.patch.dict(os.environ, {
            'CLAUDE_SKILLS_LIB': str(LIB),
            'FLEET_DISPATCH_TABLE': str(TABLE_PATH),
            # The tickets root: the ticket's workspace is found under it.
            'REPOS_ROOT': str(self.ws.root),
            'HOME': str(self.ws.root / 'home'),
            'TICKET_TMP_DIR': str(self.ws.root / 'scratch'),
        })
        env.start()
        self.addCleanup(env.stop)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'))
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)
        self.spawned = []     # (step_id, kwargs) of every worker asked for
        self.finalized = []   # (exit_code, gate_stop_code, already_logged)
        self.generation = 0
        for target, name, repl in (
                (self.sup, 'spawn_phase', self._spawn_phase),
                (sup_mod._orchestration_mod, 'finalize_terminal',
                 self._finalize),
                (sup_mod, '_notify_gate_stop', mock.Mock())):
            patch = mock.patch.object(target, name, repl)
            patch.start()
            self.addCleanup(patch.stop)

    def _spawn_phase(self, tid, step_id, log_file, table=None, **kwargs):
        self.spawned.append((step_id, kwargs))
        self.bracket_at_fork = self.ws.has('|EXEC|plan-review|waiting|')
        # What the real spawn writes before the worker starts.
        spawn = phase_mod.build_phase_spawn(
            table, step_id, tid, log_file,
            instructions=kwargs.get('instructions'),
            from_step=kwargs.get('from_step', ''))
        phase_mod.write_spawn_meta(
            tid, spawn, 'sid-1',
            bracket_open=kwargs.get('bracket_open', False))
        return 1

    def _finalize(self, table, tid, exit_code, gate_stop_code, log_file,
                  **kwargs):
        self.finalized.append(
            (exit_code, gate_stop_code, kwargs.get('already_logged', False)))

    def dispatch(self, step_id):
        return self.sup._dispatch_step_locked(
            TID, step_id, self.table, self.log, '', '', 'd')

    def reap_review(self, kind, text='PLAN_REVIEW written', exit_code=0):
        """The reviewer wrote its result (or nothing) and exited."""
        if kind:
            self.ws.result(kind)
        self.generation += 1
        (self.state_dir / f'{TID}-exec-gen{self.generation}.json').write_text(
            json.dumps({'result': text}))
        entry = {'phase': 'EXEC', 'step_id': 'STEP_2_2', 'log_file': self.log,
                 'hb_log_file': '', 'env_file': '', 'reason': 'd',
                 'log_line_offset': 0, 'generation': self.generation}
        self.sup._advance_phase_dispatch_locked(TID, entry, exit_code, 'exit')

    def steps(self):
        return [step for step, _ in self.spawned]


class ReviewLimitAtResumeTest(_Case):
    """A dispatch of the PR review after reviews that ended BLOCK: at the
    review limit no worker is started and the run stops with the loop's
    gate-stop code."""

    def _blocked(self, count):
        self.ws.add('IMPLEMENT|implement|done|Smooth',
                    'VERIFY|verify|done|PASS')
        for _ in range(count):
            self.ws.add('PR-REVIEW|pr-review|done|BLOCK — a finding',
                        'META|outcome|info|stopped: gate-stop ')

    def test_below_the_limit_the_review_runs_again(self):
        limit = self.table.loop('STEP_4_6')['max_iterations']
        self._blocked(limit - 1)
        self.assertTrue(self.dispatch('STEP_4_6'))
        self.assertEqual(self.steps(), ['STEP_4_6'])
        self.assertEqual(self.finalized, [])

    def test_at_the_limit_no_review_is_started(self):
        loop = self.table.loop('STEP_4_6')
        self._blocked(loop['max_iterations'])
        self.assertTrue(self.dispatch('STEP_4_6'))
        self.assertEqual(self.steps(), [])
        self.assertEqual(self.finalized, [(1, loop['gate_stop_code'], False)])

    def test_a_review_that_passed_since_is_not_stopped(self):
        self._blocked(self.table.loop('STEP_4_6')['max_iterations'])
        self.ws.add('PR-REVIEW|pr-review|done|OK — fine')
        self.assertTrue(self.dispatch('STEP_4_6'))
        self.assertEqual(self.steps(), ['STEP_4_6'])
        self.assertEqual(self.finalized, [])


class DispatchTest(_Case):

    def test_pass_spawns_the_reviewer_then_goes_to_the_gate(self):
        self.ws.exec_done()
        self.assertTrue(self.dispatch('STEP_2_2'))
        step, kwargs = self.spawned[0]
        self.assertEqual(step, 'STEP_2_2')
        self.assertIn(f'Ticket: {TID}. Review round: 1.',
                      kwargs['instructions'])
        self.assertTrue(kwargs['bracket_open'])
        # The bracket the script closes, opened before the fork.
        self.assertTrue(self.bracket_at_fork)
        # The script got the workspace by path, not by its own lookup.
        self.assertIn(str(self.ws.ticket_dir / 'plan-review.md'),
                      kwargs['instructions'])
        with mock.patch.object(self.sup, '_dispatch_step_locked') as nxt:
            self.reap_review('pass')
        self.assertEqual(nxt.call_args[0][1], 'STEP_2_5')
        self.assertTrue(self.ws.has('|EXEC|plan-review|done|PASS round#1'))
        self.assertFalse(self.ws.has('spawn-unpaired'))
        self.assertEqual(self.finalized, [])

    def test_revise_then_pass(self):
        self.ws.exec_done()
        self.dispatch('STEP_2_2')
        # BLOCKED: the reap dispatches STEP_2, which is the plan revision.
        self.reap_review('block')
        self.assertEqual(self.steps(), ['STEP_2_2', 'STEP_2'])
        kwargs = self.spawned[1][1]
        self.assertEqual(kwargs['from_step'],
                         phase_mod.PLAN_REVISE_FROM_STEP)
        self.assertTrue(kwargs['instructions'].strip())
        self.assertNotEqual(kwargs['instructions'],
                            self.spawned[0][1]['instructions'])
        # EXEC finished: fleetd writes its terminal line (tested below),
        # and the review runs again as round 2.
        self.ws.add('EXEC|exec|done|revised')
        self.dispatch('STEP_2_2')
        self.assertIn('Review round: 2.', self.spawned[2][1]['instructions'])
        with mock.patch.object(self.sup, '_dispatch_step_locked') as nxt:
            self.reap_review('pass')
        self.assertEqual(nxt.call_args[0][1], 'STEP_2_5')
        self.assertEqual(self.finalized, [])

    def test_a_restart_before_the_revision_still_spawns_the_revision(self):
        self.ws.exec_done()
        self.dispatch('STEP_2_2')
        with mock.patch.object(self.sup, '_dispatch_step_locked'):
            self.reap_review('block')
        # A new supervisor finds the ticket at STEP_2 and reads the log.
        self.assertTrue(self.dispatch('STEP_2'))
        self.assertEqual(self.spawned[-1][1]['from_step'],
                         phase_mod.PLAN_REVISE_FROM_STEP)

    def test_blocked_at_the_cap_stops_with_the_scripts_own_stop(self):
        cap = int(self.table.get('STEP_2_2')['revise_loop']['max_iterations'])
        self.ws.exec_done()
        for _round in range(cap - 1):
            self.dispatch('STEP_2_2')
            self.reap_review('block')
            self.ws.add('EXEC|exec|done|revised')
        self.assertEqual(self.finalized, [])
        self.dispatch('STEP_2_2')
        self.reap_review('block')
        self.assertEqual(self.steps(),
                         ['STEP_2_2', 'STEP_2'] * (cap - 1) + ['STEP_2_2'])
        self.assertEqual(
            self.finalized,
            [(1, phase_mod.GATE_STOP_PLAN_REVIEW_BLOCKED, True)])
        self.assertEqual(sum(
            '|META|gate-stop|fail|ADVERSARIAL_BLOCKED' in line
            for line in self.ws.lines()), 1)

    def test_a_stopped_plan_dispatched_again_is_redone_then_reviewed(self):
        # What detect-resume.sh does for the manual router: EXEC again from
        # create-artifact, then a new review. Never the gate, never a
        # second stop with nothing run.
        cap = int(self.table.get('STEP_2_2')['revise_loop']['max_iterations'])
        self.ws.exec_done()
        for _round in range(cap - 1):
            self.dispatch('STEP_2_2')
            self.reap_review('block')
            self.ws.add('EXEC|exec|done|revised')
        self.dispatch('STEP_2_2')
        self.reap_review('block')
        self.assertEqual(len(self.finalized), 1)
        self.spawned = []
        with mock.patch.object(phase_mod, 'run_gate_check',
                               side_effect=AssertionError('gate ran')):
            self.assertTrue(self.dispatch('STEP_2_2'))
        self.assertEqual(self.steps(), ['STEP_2'])
        kwargs = self.spawned[0][1]
        self.assertEqual(kwargs['from_step'],
                         phase_mod.PLAN_REVISE_FROM_STEP)
        self.assertNotIn('instructions', kwargs)
        self.assertEqual(len(self.finalized), 1)
        # The same when the ticket is found at STEP_2.
        self.dispatch('STEP_2')
        self.assertEqual(self.spawned[-1][1]['from_step'],
                         phase_mod.PLAN_REVISE_FROM_STEP)
        # EXEC ran again: a new review, round 1 of a new count.
        self.ws.add('EXEC|exec|done|redone')
        self.dispatch('STEP_2_2')
        self.assertEqual(self.steps()[-1], 'STEP_2_2')
        self.assertIn('Review round: ', self.spawned[-1][1]['instructions'])
        with mock.patch.object(self.sup, '_dispatch_step_locked') as nxt:
            self.reap_review('pass')
        self.assertEqual(nxt.call_args[0][1], 'STEP_2_5')

    def test_no_verdict_stops_and_never_reaches_the_gate(self):
        self.ws.exec_done()
        self.dispatch('STEP_2_2')
        with mock.patch.object(self.sup, '_dispatch_step_locked') as nxt:
            self.reap_review(None, text='', exit_code=1)
        nxt.assert_not_called()
        self.assertEqual(
            self.finalized,
            [(1, phase_mod.GATE_STOP_PLAN_REVIEW_NO_VERDICT, True)])
        self.assertTrue(
            self.ws.has('|META|gate-stop|fail|PLAN_REVIEW_NO_VERDICT'))

    def test_a_reviewed_plan_goes_to_the_gate_without_a_second_review(self):
        self.ws.exec_done()
        self.dispatch('STEP_2_2')
        with mock.patch.object(self.sup, '_dispatch_step_locked'):
            self.reap_review('pass')
        with mock.patch.object(self.sup, '_dispatch_step_locked',
                               wraps=self.sup._dispatch_step_locked) as nxt, \
                mock.patch.object(phase_mod, 'run_gate_check',
                                  side_effect=AssertionError('gate ran')):
            try:
                self.dispatch('STEP_2_2')
            except AssertionError:
                pass
        self.assertEqual(self.steps(), ['STEP_2_2'])
        self.assertEqual([c[0][1] for c in nxt.call_args_list][:2],
                         ['STEP_2_2', 'STEP_2_5'])

    def _no_workspace(self):
        empty = self.ws.root / 'elsewhere'
        empty.mkdir(exist_ok=True)
        # Neither folder fleetd looks in holds the workspace.
        return mock.patch.dict(os.environ, {'REPOS_ROOT': str(empty),
                                            'FLEETD_WORKSPACE': str(empty)})

    def _stopped_unreviewed(self):
        self.assertTrue(self.ws.has(
            '|META|plan-review|fail|ticket workspace not resolved'))
        self.assertEqual(
            self.finalized,
            [(1, phase_mod.GATE_STOP_PLAN_REVIEW_NO_VERDICT, False)])

    def test_an_unresolved_workspace_is_a_stop_never_a_skip(self):
        # Without the workspace plan-review.sh reads a complex ticket as
        # not complex and answers skip.
        self.ws.exec_done()
        with self._no_workspace(), \
                mock.patch.object(self.sup, '_dispatch_step_locked',
                                  wraps=self.sup._dispatch_step_locked) as nxt:
            self.dispatch('STEP_2_2')
        self.assertEqual([c[0][1] for c in nxt.call_args_list], ['STEP_2_2'])
        self.assertEqual(self.spawned, [])
        self.assertFalse(self.ws.has('|EXEC|plan-review|skip|'))
        self._stopped_unreviewed()

    def test_an_unresolved_workspace_at_reap_is_a_stop(self):
        self.ws.exec_done()
        self.dispatch('STEP_2_2')
        with self._no_workspace(), \
                mock.patch.object(self.sup, '_dispatch_step_locked') as nxt:
            self.reap_review('pass')
        nxt.assert_not_called()
        self.assertFalse(self.ws.has('|EXEC|plan-review|done|'))
        self._stopped_unreviewed()

    def test_an_unresolved_workspace_before_a_revision_is_a_stop(self):
        self.ws.exec_done()
        self.dispatch('STEP_2_2')
        with mock.patch.object(self.sup, '_dispatch_step_locked'):
            self.reap_review('block')
        self.spawned = []
        with self._no_workspace():
            self.dispatch('STEP_2')
        self.assertEqual(self.spawned, [])
        self._stopped_unreviewed()

    def test_a_missing_script_stops_with_router_step_unavailable(self):
        self.ws.exec_done()
        empty = self.ws.root / 'nolib'
        empty.mkdir()
        with mock.patch.dict(os.environ, {'CLAUDE_SKILLS_LIB': str(empty)}):
            self.dispatch('STEP_2_2')
        self.assertEqual(self.spawned, [])
        code = orchestration.GATE_STOP_ROUTER_STEP_UNAVAILABLE
        self.assertEqual(self.finalized, [(1, code, False)])
        self.assertTrue(self.ws.has(f'|META|router-step|fail|{code}'))

    def test_a_prepare_that_fails_is_logged_and_stops(self):
        self.ws.exec_done()
        failed = router_step.PlanReviewPrepare(
            False, '', 0, '', '', 'exit 3', False)
        with mock.patch.object(router_step, 'plan_review_prepare',
                               return_value=failed):
            self.dispatch('STEP_2_2')
        self.assertEqual(self.spawned, [])
        self.assertTrue(self.ws.has(
            '|META|plan-review|fail|prepare gave no answer: exit 3'))
        self.assertEqual(self.finalized[0][:2],
                         (1, phase_mod.GATE_STOP_PLAN_REVIEW_NO_VERDICT))

    def test_revise_instructions_that_fail_stop_the_run(self):
        self.ws.exec_done()
        self.dispatch('STEP_2_2')
        failed = router_step.PlanReviewRevise(False, '', 0, 'exit 3', False)
        with mock.patch.object(router_step, 'plan_review_revise',
                               return_value=failed):
            self.reap_review('block')
        self.assertEqual(self.steps(), ['STEP_2_2'])
        self.assertTrue(self.ws.has(
            '|META|plan-review|fail|revise instructions not written'))
        self.assertEqual(len(self.finalized), 1)

    def test_the_hook_is_asked_before_the_reviewer_and_before_a_stop(self):
        self.ws.exec_done()
        asked = []

        def hook(tid, step_from, step_to, position):
            asked.append(step_to)
            return phase_mod.TRANSITION_ALLOW

        with mock.patch.object(phase_mod, 'transition_hook', hook):
            self.dispatch('STEP_2_2')
            self.reap_review(None, text='')
        self.assertEqual(asked, ['STEP_2_2', phase_mod.TRANSITION_TERMINAL])

    def test_a_hook_that_refuses_runs_no_script_and_spawns_nothing(self):
        self.ws.exec_done()
        before = self.ws.lines()
        with mock.patch.object(phase_mod, 'transition_hook',
                               side_effect=RuntimeError('no')):
            self.assertFalse(self.dispatch('STEP_2_2'))
        self.assertEqual(self.spawned, [])
        self.assertEqual(self.ws.lines(), before)


class SimpleTicketTest(_Case):

    complexity = 'simple'

    def test_a_simple_ticket_is_skipped_to_the_gate(self):
        self.ws.exec_done()
        with mock.patch.object(self.sup, '_dispatch_step_locked',
                               wraps=self.sup._dispatch_step_locked) as nxt, \
                mock.patch.object(phase_mod, 'run_gate_check',
                                  side_effect=AssertionError('gate ran')):
            try:
                self.dispatch('STEP_2_2')
            except AssertionError:
                pass
        self.assertEqual(self.spawned, [])
        self.assertEqual([c[0][1] for c in nxt.call_args_list][:2],
                         ['STEP_2_2', 'STEP_2_5'])
        self.assertTrue(
            self.ws.has('|EXEC|plan-review|skip|complexity=simple'))


class ExecTerminalTest(_Case):

    def test_fleetd_writes_the_exec_terminal_the_script_reads(self):
        self.ws.add('META|plan-review|info|router',
                    'EXEC|create-artifact|done|openspec')
        result = phase_mod.PhaseOutcome('done', '', 'test', 'plan written')
        self.assertTrue(self.sup._write_exec_terminal_locked(
            TID, self.table, result, self.log, '', ''))
        self.assertTrue(self.ws.has('|EXEC|exec|done|'))
        self.assertEqual(router_step.plan_review_state(
            self.log, self.ws.env, lib_dir=LIB), 'review')

    def test_a_reaped_exec_that_cannot_write_its_terminal_stops(self):
        self.ws.add('META|plan-review|info|router',
                    'EXEC|create-artifact|done|openspec')
        entry = {'phase': 'EXEC', 'step_id': 'STEP_2', 'log_file': self.log,
                 'hb_log_file': '', 'env_file': '', 'reason': 'd',
                 'log_line_offset': 0, 'generation': 1}
        with mock.patch.object(phase_mod, 'phase_terminal_write',
                               side_effect=OSError('disk')), \
                mock.patch.object(self.sup, '_dispatch_step_locked') as nxt:
            self.sup._advance_phase_dispatch_locked(TID, entry, 0, 'exit')
        nxt.assert_not_called()
        self.assertEqual(len(self.finalized), 1)
        self.assertTrue(self.ws.has(
            '|META|plan-review|fail|EXEC terminal line not written'))


class TicketsRootTest(_Case):
    """The workspace is found where the worker made it: under the tickets
    root (`FLEETD_WORKSPACE`), then under REPOS_ROOT. A deployment where the
    two differ (tickets root `project`, REPOS_ROOT `repos`) used to stop
    every ticket after EXEC with PLAN_REVIEW_NO_VERDICT."""

    def _roots(self, tickets_root, repos_root):
        return mock.patch.dict(os.environ, {
            'FLEETD_WORKSPACE': str(tickets_root),
            'REPOS_ROOT': str(repos_root)})

    def _reviewed(self):
        self.assertEqual(self.steps(), ['STEP_2_2'])
        self.assertIn(str(self.ws.ticket_dir / 'plan-review.md'),
                      self.spawned[0][1]['instructions'])
        self.assertFalse(self.ws.has('ticket workspace not resolved'))
        self.assertEqual(self.finalized, [])

    def test_workspace_only_under_the_tickets_root_is_reviewed(self):
        self.ws.exec_done()
        repos = self.ws.root / 'repos'   # holds `app`, no workspace
        with self._roots(self.ws.root, repos):
            self.assertTrue(self.dispatch('STEP_2_2'))
        self._reviewed()

    def test_workspace_only_under_repos_root_is_still_found(self):
        self.ws.exec_done()
        elsewhere = self.ws.root / 'elsewhere'
        elsewhere.mkdir()
        with self._roots(elsewhere, self.ws.root):
            self.assertTrue(self.dispatch('STEP_2_2'))
        self._reviewed()

    def test_equal_folders_are_unchanged(self):
        self.ws.exec_done()
        with self._roots(self.ws.root, self.ws.root):
            self.assertTrue(self.dispatch('STEP_2_2'))
        self._reviewed()

    def test_the_stop_names_both_folders(self):
        self.ws.exec_done()
        with self._no_workspace_both():
            self.dispatch('STEP_2_2')
        self.assertTrue(self.ws.has(
            '|META|plan-review|fail|ticket workspace not resolved under '
            'the tickets root or REPOS_ROOT'))

    def _no_workspace_both(self):
        empty = self.ws.root / 'elsewhere'
        empty.mkdir(exist_ok=True)
        return self._roots(empty, empty)

    def _post_spawn_ticket_dir(self, tickets_root, repos_root):
        env_file = self.ws.root / 'ticket.env'
        env_file.write_text(f'export REPOS_ROOT="{repos_root}"\n')
        entry = {'generation': 1}
        with self._roots(tickets_root, 'unused'), \
                mock.patch.object(router_step, 'post_spawn') as post:
            self.sup._router_step_post_spawn_locked(
                TID, entry, 'implement', self.log, str(env_file), {})
        kwargs = post.call_args.kwargs
        # REPOS_ROOT still goes to post_spawn as before.
        self.assertEqual(kwargs['repos_root'], str(repos_root))
        return kwargs['ticket_dir']

    def test_post_spawn_gets_the_workspace_under_the_tickets_root(self):
        repos = self.ws.root / 'repos'
        self.assertEqual(self._post_spawn_ticket_dir(self.ws.root, repos),
                         str(self.ws.ticket_dir))

    def test_post_spawn_still_finds_the_workspace_under_repos_root(self):
        elsewhere = self.ws.root / 'elsewhere'
        elsewhere.mkdir()
        self.assertEqual(
            self._post_spawn_ticket_dir(elsewhere, self.ws.root),
            str(self.ws.ticket_dir))

    def test_post_spawn_with_equal_folders_is_unchanged(self):
        self.assertEqual(
            self._post_spawn_ticket_dir(self.ws.root, self.ws.root),
            str(self.ws.ticket_dir))


class FactsTicketsRootTest(_Case):
    """With control facts on, fleetd reads notes.md where the worker made
    the workspace, and the merge's class read gets the tickets root."""

    def _roots(self, tickets_root, repos_root):
        return mock.patch.dict(os.environ, {
            'FLEETD_WORKSPACE': str(tickets_root),
            'REPOS_ROOT': str(repos_root)})

    def _notes_class(self, tickets_root, repos_root):
        from fleetd import facts as facts_mod
        self.sup._facts_mod = facts_mod
        with self._roots(tickets_root, repos_root):
            return self.sup._facts_notes_class(TID)

    def test_notes_under_the_tickets_root(self):
        self.assertEqual(
            self._notes_class(self.ws.root, self.ws.root / 'repos'),
            'complex')

    def test_notes_under_repos_root_only(self):
        elsewhere = self.ws.root / 'elsewhere'
        elsewhere.mkdir()
        self.assertEqual(self._notes_class(elsewhere, self.ws.root),
                         'complex')

    def test_notes_with_equal_folders(self):
        self.assertEqual(self._notes_class(self.ws.root, self.ws.root),
                         'complex')

    def test_the_item_ctx_names_the_tickets_root(self):
        with self._roots(self.ws.root, self.ws.root / 'repos'):
            ctx = self.sup._post_dispatch_ctx(TID, {'log_file': self.log})
        self.assertEqual(ctx['tickets_root'], str(self.ws.root))
        self.assertNotIn('tickets_root', ctx['env'])


class WorkspaceDirTest(unittest.TestCase):
    """`resolve_workspace_dir`: tickets root first, then REPOS_ROOT."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.tickets = self.root / 'project'
        self.repos = self.root / 'repos'
        self.tickets.mkdir()
        self.repos.mkdir()

    def _make(self, where, slug='thing'):
        path = where / f'{TID}--{slug}'
        path.mkdir()
        return str(path)

    def test_the_repos_root_lookup_is_unchanged(self):
        # The old call (origin/main has it): one folder found, two not.
        found = self._make(self.repos)
        self.assertEqual(phase_mod._resolve_ticket_dir(TID, str(self.repos)),
                         found)
        self._make(self.repos, 'other')
        self.assertIsNone(phase_mod._resolve_ticket_dir(TID,
                                                        str(self.repos)))

    def test_unknown_tickets_root_is_repos_root_alone(self):
        found = self._make(self.repos)
        self.assertEqual(
            phase_mod.resolve_workspace_dir(TID, '', str(self.repos)), found)

    def test_tickets_root_wins_over_repos_root(self):
        found = self._make(self.tickets)
        self._make(self.repos)
        self.assertEqual(phase_mod.resolve_workspace_dir(
            TID, str(self.tickets), str(self.repos)), found)

    def test_several_under_the_tickets_root_is_unresolved(self):
        self._make(self.tickets, 'a')
        self._make(self.tickets, 'b')
        self._make(self.repos)
        self.assertIsNone(phase_mod.resolve_workspace_dir(
            TID, str(self.tickets), str(self.repos)))


class OneRuleTest(unittest.TestCase):
    """Phase dispatch and the facts recorder find a workspace by one rule
    (`ticket_workspace`), so they never read two different folders. A link
    named for the ticket in the tickets root ends the search with None."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.tickets = self.root / 'project'
        self.repos = self.root / 'repos'
        self.elsewhere = self.root / 'elsewhere'
        for d in (self.tickets, self.repos, self.elsewhere):
            d.mkdir()
        (self.elsewhere / 'notes.md').write_text(
            '## Complexity\n**Score:** simple\n')

    def _real(self, where, slug='real'):
        path = where / f'{TID}--{slug}'
        path.mkdir()
        (path / 'notes.md').write_text('## Complexity\n**Score:** simple\n')
        return str(path)

    def _link(self, where, slug='link'):
        (where / f'{TID}--{slug}').symlink_to(self.elsewhere)

    def _answers(self):
        from fleetd import facts as facts_mod
        t, r = str(self.tickets), str(self.repos)
        return (phase_mod.resolve_workspace_dir(TID, t, r),
                facts_mod.ticket_dir(TID, r, t),
                phase_mod.resolve_ticket_complexity(
                    TID, repos_root=r, lib_dir=str(LIB), tickets_root=t))

    def test_a_link_in_the_tickets_root_ends_the_search(self):
        self._link(self.tickets)
        self._real(self.repos)
        self.assertEqual(self._answers(), (None, None, ''))

    def test_a_link_and_a_folder_in_the_tickets_root_are_none(self):
        self._link(self.tickets)
        self._real(self.tickets)
        self._real(self.repos)
        self.assertEqual(self._answers(), (None, None, ''))

    def test_a_link_under_repos_root_is_none(self):
        self._link(self.repos)
        self.assertEqual(self._answers(), (None, None, ''))

    def test_a_link_inside_a_linked_folder_is_not_entered(self):
        inner = self.elsewhere / 'sub'
        inner.mkdir()
        (inner / f'{TID}--deep').mkdir()
        (self.tickets / 'linked').symlink_to(inner)
        found = self._real(self.repos)
        self.assertEqual(self._answers()[:2], (found, found))

    def test_a_plain_file_of_that_name_is_not_counted(self):
        (self.tickets / f'{TID}--file').write_text('x')
        found = self._real(self.repos)
        self.assertEqual(self._answers(), (found, found, 'simple'))

    def test_one_real_folder_in_the_tickets_root(self):
        found = self._real(self.tickets)
        self._real(self.repos)
        self.assertEqual(self._answers(), (found, found, 'simple'))


class GateCheckCwdTest(_Case):
    """gate-check.sh runs in the tickets root, as the manual router runs
    it, so its `resolve_ticket_dir "$TID" "."` finds the workspace."""

    def test_run_gate_check_runs_in_the_given_folder(self):
        lib = self.ws.root / 'stublib'
        lib.mkdir()
        out = self.ws.root / 'gate-cwd'
        (lib / 'gate-check.sh').write_text(f'pwd -P >"{out}"\nexit 0\n')
        self.assertEqual(phase_mod.run_gate_check(
            TID, self.log, lib_dir=str(lib), cwd=str(self.ws.ticket_dir)), 0)
        self.assertEqual(out.read_text().strip(),
                         str(self.ws.ticket_dir.resolve()))

    def test_the_entry_gate_gets_the_tickets_root(self):
        self.ws.exec_done()
        with mock.patch.dict(os.environ,
                             {'FLEETD_WORKSPACE': str(self.ws.root)}), \
                mock.patch.object(phase_mod, 'run_gate_check',
                                  return_value=2) as gate:
            self.dispatch('STEP_2_5')
        self.assertEqual(gate.call_args.kwargs.get('cwd'), str(self.ws.root))


class SkipDecisionTest(unittest.TestCase):

    def test_only_a_verdict_or_an_inline_review_reaches_the_gate(self):
        # `stopped` is a plan dispatched again after its stop: EXEC again.
        cases = {'resolved': 'skip', 'off': 'skip', 'revise': 'retry',
                 'stopped': 'retry', 'review': '', '': '', 'x': ''}
        for state, word in cases.items():
            with self.subTest(state=state):
                self.assertEqual(
                    phase_mod.plan_review_skip_decision(state), word)


if __name__ == '__main__':
    unittest.main()
