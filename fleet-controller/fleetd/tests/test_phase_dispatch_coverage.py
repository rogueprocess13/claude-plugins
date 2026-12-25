"""Coverage of the dispatch table under phase dispatch
(phase-dispatch-complete, design D13 and D15).

What this file holds:

- a characterisation of what fleetd runs after an IMPLEMENT worker today;
- `OPEN_GAPS`, the list of steps and items phase dispatch does not cover yet,
  each with the slice that closes it. A test fails when a listed gap is
  already covered (remove it from the list) and when a gap is open that the
  list does not name;
- the table assertions: a supervisor branch per step, an executor per item, a
  reason per `router-only` item, with two negative controls;
- the two seams for the later control-plane phases: the whole-ticket spawn
  guard and the transition hook;
- gate reconcile parity with `detect-resume.sh`.

Every router-step call is stubbed and no worker is forked. Kept out of
`test_supervisor.py`, which is not to grow.
"""

import copy
import json
import os
import shutil
import subprocess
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

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
              / 'dispatch-table.json')
DETECT_RESUME = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills'
                 / 'ticket-detect-resume' / 'detect-resume.sh')
ROUTER_SKILL = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-auto'
                / 'SKILL.md')
TID = 'TST-1'

# Gaps of phase dispatch that are still open, and the slice of
# phase-dispatch-complete that closes each. A slice that closes a gap removes
# its line; the list is empty when the change is complete.
OPEN_GAPS = {
}

# A coverage problem of the table maps to the gap that explains it.
_PROBLEM_GAPS = {
}

_STUB = '''#!/usr/bin/env bash
printf '%s %s\\n' "$(basename "$0")" "$*" >> "$PDC_RAN_FILE"
# The result keys the item runner asks for (`expects`, FLOW_RC).
echo "PLANNED_FEEDBACK=skip"
echo "FLOW_RC=0"
echo "NEXT=${PDC_NEXT:-STEP_5}"
exit 0
'''


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


def _phase_result_line(phase, verdict):
    payload = {'schema_version': 1, 'phase': phase, 'verifier': 'x',
               'claimed_verdict': verdict, 'parse_status': 'ok',
               'parse_error': ''}
    return (f'2026-11-11T10:00:00Z|META|phase-result|info|'
            f'{json.dumps(payload)}\n')


def _post_spawn_lines(phase, verdict):
    """What `router-step.sh post-spawn` writes: for VERIFY and PR-REVIEW its
    route anchor first, then the parser's record (#1012 review M1: a
    STEP_4_6 record counts only after the anchor)."""
    anchor = ''
    if phase in ('VERIFY', 'PR-REVIEW'):
        anchor = (f'2026-11-11T10:00:00Z|META|phase-route-anchor|info|'
                  f'{phase} attempt=1\n')
    return anchor + (_phase_result_line(phase, verdict) if verdict else '')


class _Base(unittest.TestCase):
    """A supervisor over a scratch state dir, with a stub script directory
    in place of the pipeline's lib so a test sees exactly what fleetd ran."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = Path(self._tmp.name)
        self.state_dir = root / 'state'
        self.state_dir.mkdir()
        self.log_file = self.state_dir / f'{TID}-pipeline.log'
        self.log_file.write_text('')
        self.stub_lib = root / 'lib'
        self.stub_lib.mkdir()
        self.ran_file = root / 'ran.txt'
        self.ran_file.write_text('')
        for name in ('outcome-label-check.sh', 'planned-feedback-write.sh',
                     'return-completeness-check.sh', 'flow-run.sh',
                     'flow.sh', 'plan-commit.sh', 'router-step.sh'):
            script = self.stub_lib / name
            # The path is written into the stub: the item runner passes a
            # named environment, so a test variable would not reach it.
            script.write_text(_STUB.replace('$PDC_RAN_FILE',
                                            str(self.ran_file)))
            script.chmod(0o755)
        env = mock.patch.dict(os.environ, {
            router_step.FLAG: 'true',
            'CLAUDE_SKILLS_LIB': str(self.stub_lib),
            'FLEET_TICKET_FLOW_SH': str(self.stub_lib / 'flow.sh'),
            'FLEET_DISPATCH_TABLE': str(TABLE_PATH),
            'PDC_RAN_FILE': str(self.ran_file),
        })
        env.start()
        self.addCleanup(env.stop)
        self.addCleanup(self._tmp.cleanup)

    def _sup(self):
        return sup_mod.Supervisor(state_dir=str(self.state_dir),
                                  pidfile=str(self.state_dir / 'test.pid'))

    def _table(self):
        return phase_mod.DispatchTable.load(TABLE_PATH)

    def _entry(self, step_id, phase, **extra):
        entry = {'phase': phase, 'step_id': step_id,
                 'log_file': str(self.log_file), 'hb_log_file': '',
                 'env_file': '', 'reason': 'dispatched', 'log_line_offset': 0,
                 'generation': 1}
        entry.update(extra)
        return entry

    def _ran(self):
        return self.ran_file.read_text().splitlines()

    def _reap(self, sup, step_id, phase, verdict='PASS', exit_code=0):
        """Reap one phase worker whose post-spawn recorded `verdict`.

        Returns the mocks a test reads: `spawn_phase`, `spawn_pr_iterate`
        and `finalize_terminal`."""
        def _post_spawn(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write(_post_spawn_lines(phase_arg, verdict))
            return router_step.PostSpawn(True, '', '')

        skip = router_step.Inspector(True, 'skip', '', '')
        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=skip), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase, \
                mock.patch.object(sup, 'spawn_pr_iterate') as spawn_iter, \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal') as finalize:
            sup._advance_phase_dispatch_locked(
                TID, self._entry(step_id, phase), exit_code, 'exit')
            # The items that talk to the network run after the lock is
            # released; their result is applied here, as the main loop does.
            sup._drain_offlock()
        return spawn_phase, spawn_iter, finalize


# ── 1.1 characterisation, 1.2 the open-gap list ─────────────────────────────

class OpenGapTest(_Base):

    def _implement_items_ran(self):
        """Which of the three STEP_4 items fleetd ran after IMPLEMENT."""
        spawn_phase, _iter, _fin = self._reap(self._sup(), 'STEP_4',
                                              'IMPLEMENT')
        # The transition itself is not in question: implement goes to verify.
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_5')
        ran = self._ran()
        return {
            'outcome-label-check.sh': any(
                line.startswith('outcome-label-check.sh ') for line in ran),
            'planned-feedback-write.sh': any(
                line.startswith('planned-feedback-write.sh ')
                for line in ran),
            'implement-complete': any(
                'implement-complete' in line for line in ran),
        }

    def test_characterise_the_step_4_items_after_implement(self):
        # Task 1.1. Today none of the three runs under phase dispatch.
        ran = self._implement_items_ran()
        if 'G1a' in OPEN_GAPS:
            self.assertEqual(set(ran.values()), {False}, ran)
        else:
            self.assertEqual(set(ran.values()), {True}, ran)

    def _g1a_open(self):
        ran = set(self._implement_items_ran().values())
        self.assertEqual(len(ran), 1, 'the STEP_4 items ran in part')
        return ran == {False}

    def _g1b_open(self):
        runner = mock.Mock(return_value=orchestration.StepResult(
            'auto_merge', orchestration.SKIPPED, 'probe', False, None))
        with mock.patch.object(orchestration, 'run_auto_merge', runner):
            self._reap(self._sup(), 'STEP_4_6', 'PR-REVIEW')
        return not runner.called

    def _g4_open(self):
        # A person's comment after a passed review (the feedback check's
        # notice) starts no agent of its own: the route is STEP_5, as with
        # no comment, and the notice waits for the main loop.
        self.ran_file.write_text('')
        with mock.patch.dict(os.environ, {'FLEET_ROUTER_STEP_TIMEOUT': '20'}), \
                mock.patch.object(orchestration, 'run_auto_merge',
                                  return_value=orchestration.StepResult(
                                      'auto_merge', orchestration.SKIPPED,
                                      'probe', False, None)), \
                mock.patch.object(
                    orchestration, 'run_pr_feedback_check',
                    return_value=orchestration.StepResult(
                        'pr_feedback_check', orchestration.OK, 'STEP_5',
                        False, 0, 'acme/app#12')):
            sup = self._sup()
            spawn_phase, _iter, _fin = self._reap(sup, 'STEP_4_6', 'PR-REVIEW')
        return ([c[0][1] for c in spawn_phase.call_args_list] != ['STEP_5']
                or sup._pr_comment_notices != [(TID, 'acme/app#12')])

    def _g1c_open(self):
        self.ran_file.write_text('')
        self._reap(self._sup(), 'STEP_4_5', 'VERIFY')
        return not any(line.startswith('return-completeness-check.sh ')
                       and '--refresh' in line for line in self._ran())

    def _g3_open(self):
        sup = self._sup()
        with mock.patch.object(sup, 'spawn_phase') as spawn_phase, \
                mock.patch.object(sup, 'spawn_router_aux') as spawn_aux:
            sup._dispatch_step_locked(
                TID, 'STEP_5', self._table(), str(self.log_file), '', '',
                'dispatched')
        return not (spawn_phase.called or spawn_aux.called)

    def _g5_open(self):
        return phase_mod.PR_ITERATE not in self._table().step_ids()

    def _g6_open(self):
        sup = self._sup()
        with mock.patch.object(phase_mod, 'run_gate_check',
                               return_value=0) as gate:
            self._reap(sup, phase_mod.PR_ITERATE, 'PR-REVIEW', verdict='')
        return not any(call.kwargs.get('mode') == 'reapprove'
                       for call in gate.call_args_list)

    def test_open_gaps_are_exactly_the_listed_ones(self):
        # Task 1.2. Fails when a listed gap is already covered, and when a
        # gap is open that the list does not name.
        open_now = set()
        unexplained = []
        for problem in orchestration.coverage_problems(self._table()):
            gap = _PROBLEM_GAPS.get((problem.code, problem.step_id))
            if gap is None:
                unexplained.append(problem)
            else:
                open_now.add(gap)
        self.assertEqual(unexplained, [])
        for gap, probe in (('G1a', self._g1a_open), ('G1b', self._g1b_open),
                           ('G1c', self._g1c_open), ('G3', self._g3_open),
                           ('G4', self._g4_open),
                           ('G5', self._g5_open), ('G6', self._g6_open)):
            if probe():
                open_now.add(gap)
        # Every gap is closed: nothing is left for the manual router.
        self.assertEqual(OPEN_GAPS, {})
        self.assertEqual(_PROBLEM_GAPS, {})
        self.assertEqual(
            open_now, set(OPEN_GAPS),
            'covered but still listed: '
            f'{sorted(set(OPEN_GAPS) - open_now)}; open but not listed: '
            f'{sorted(open_now - set(OPEN_GAPS))}')


# ── 1.3 to 1.5 the table ────────────────────────────────────────────────────

class TableCoverageTest(unittest.TestCase):

    def setUp(self):
        self.data = json.loads(TABLE_PATH.read_text())

    def _problems(self, data):
        return orchestration.coverage_problems(
            phase_mod.DispatchTable(data, source='test'))

    def test_every_item_names_its_executor(self):
        count = 0
        for step in self.data['steps']:
            for when in ('pre_dispatch', 'post_dispatch'):
                for item in step.get(when) or []:
                    count += 1
                    with self.subTest(step=step['step_id'],
                                      kind=item.get('kind')):
                        self.assertIn(orchestration.item_executor(item),
                                      orchestration.FLEETD_EXECUTORS)
        self.assertGreater(count, 0)

    def test_every_step_action_has_a_supervisor_branch(self):
        for step in self.data['steps']:
            with self.subTest(step=step['step_id']):
                self.assertIn(step.get('action'), phase_mod.HANDLED_ACTIONS)

    def test_routed_steps_are_the_ones_next_step_knows(self):
        # ROUTED_STEPS is a claim about next_step; hold the two together.
        table = phase_mod.DispatchTable(self.data, source='test')

        class _Result:
            result = 'done'
            verdict = 'OK'
            source = ''
            detail = ''

            def __int__(self):
                return 0

        for step in self.data['steps']:
            step_id = step['step_id']
            if step.get('action') in ('terminal', 'error'):
                continue
            try:
                phase_mod.next_step(table, step_id, _Result(), {},
                                    log_lines=[])
                routed = True
            except phase_mod.DispatchTableError:
                routed = False
            with self.subTest(step=step_id):
                self.assertEqual(routed, step_id in phase_mod.ROUTED_STEPS)

    def test_a_router_only_item_gives_its_reason_and_its_takeover(self):
        found = 0
        for step in self.data['steps']:
            for when in ('pre_dispatch', 'post_dispatch'):
                for item in step.get(when) or []:
                    if (orchestration.item_executor(item)
                            != orchestration.EXEC_ROUTER_ONLY):
                        continue
                    found += 1
                    self.assertTrue(item.get('fleetd_reason'))
                    self.assertTrue(item.get('fleetd_takeover'))
        # Plan review's two items, until the slice that dispatches it.
        self.assertEqual(found, 2 if 'G2' in OPEN_GAPS else 0)

    def test_the_result_parse_and_the_inspectors_are_post_spawn(self):
        seen = {}
        for step in self.data['steps']:
            for item in step.get('post_dispatch') or []:
                if item.get('script') == 'phase-result-parse.sh':
                    seen['parse'] = orchestration.item_executor(item)
                if item.get('kind') == 'inspector':
                    seen[f'inspector {step["step_id"]}'] = (
                        orchestration.item_executor(item))
        self.assertEqual(set(seen.values()), {orchestration.EXEC_POST_SPAWN})
        self.assertIn('parse', seen)

    def test_negative_control_an_item_with_no_executor_fails(self):
        data = copy.deepcopy(self.data)
        step = next(s for s in data['steps'] if s['step_id'] == 'STEP_4')
        del step['post_dispatch'][1]['fleetd']
        codes = {(p.code, p.step_id) for p in self._problems(data)}
        self.assertIn(('executor', 'STEP_4'), codes)

    def test_negative_control_a_fake_step_fails(self):
        data = copy.deepcopy(self.data)
        fake = copy.deepcopy(
            next(s for s in data['steps'] if s['step_id'] == 'STEP_1'))
        fake.update({'step_id': 'STEP_9', 'table_label': '`STEP_9`',
                     'aliases': []})
        data['steps'].insert(1, fake)
        codes = {(p.code, p.step_id) for p in self._problems(data)}
        self.assertIn(('unrouted', 'STEP_9'), codes)

    def test_negative_control_an_unknown_action_fails(self):
        data = copy.deepcopy(self.data)
        step = next(s for s in data['steps'] if s['step_id'] == 'STEP_1')
        step['action'] = 'teleport'
        codes = {(p.code, p.step_id) for p in self._problems(data)}
        self.assertIn(('action', 'STEP_1'), codes)

    def test_negative_control_router_only_without_a_reason_fails(self):
        data = copy.deepcopy(self.data)
        step = next(s for s in data['steps'] if s['step_id'] == 'STEP_4')
        step['post_dispatch'][1]['fleetd'] = orchestration.EXEC_ROUTER_ONLY
        codes = {(p.code, p.step_id) for p in self._problems(data)}
        self.assertIn(('router-only', 'STEP_4'), codes)


# ── 1.6 the whole-ticket spawn guard ────────────────────────────────────────

class WholeTicketGuardTest(_Base):

    def test_refuses_when_phase_dispatch_is_on(self):
        with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True), \
                mock.patch.object(sup_mod, 'spawn_worker') as spawn_worker:
            with self.assertRaises(sup_mod.WholeTicketSpawnRefused):
                sup_mod.spawn_whole_ticket(TID, 1, str(self.state_dir))
        spawn_worker.assert_not_called()

    def test_spawns_when_phase_dispatch_is_off(self):
        with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE',
                               False), \
                mock.patch.object(sup_mod, 'spawn_worker',
                                  return_value=(4242, 'sid')) as spawn_worker:
            result = sup_mod.spawn_whole_ticket(
                TID, 3, str(self.state_dir), reason='dispatched')
        self.assertEqual(result, (4242, 'sid'))
        kwargs = spawn_worker.call_args.kwargs
        self.assertEqual((kwargs['tid'], kwargs['generation']), (TID, 3))
        # A whole-ticket run names no phase prompt.
        self.assertNotIn('prompt', kwargs)

    def _queue(self, entries):
        queue = self.state_dir / (
            f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        queue.write_text(''.join(json.dumps(e) + '\n' for e in entries))

    def test_no_queue_entry_reaches_it_with_the_flag_on(self):
        # A first dispatch, an orphan re-enqueue and a campaign resume.
        self._queue([
            {'tid': 'TST-1', 'generation': 1, 'reason': 'planned-dispatch',
             'dispatch_type': 'initial'},
            {'tid': 'TST-2', 'generation': 2,
             'reason': 'orphan-reconciliation', 'dispatch_type': 'initial'},
            {'tid': 'TST-3', 'generation': 2,
             'reason': 'campaign-resume from TST-EPIC',
             'dispatch_type': 'initial'},
        ])
        sup = self._sup()
        sup._spawn_enabled = True
        sup._max_concurrent = 5
        with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True), \
                mock.patch.object(sup_mod, 'spawn_whole_ticket') as whole, \
                mock.patch.object(sup_mod, 'spawn_worker') as spawn_worker, \
                mock.patch.object(sup, '_dispatch_phase_locked',
                                  return_value=True) as phase:
            consumed = sup._consume_queue_locked()
        whole.assert_not_called()
        spawn_worker.assert_not_called()
        self.assertEqual(consumed, {'TST-1', 'TST-2', 'TST-3'})
        self.assertEqual([c.args[0] for c in phase.call_args_list],
                         ['TST-1', 'TST-2', 'TST-3'])

    def test_the_queue_uses_it_with_the_flag_off(self):
        self._queue([{'tid': 'TST-1', 'generation': 1,
                      'reason': 'dispatched', 'dispatch_type': 'initial'}])
        sup = self._sup()
        sup._spawn_enabled = True
        with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE',
                               False), \
                mock.patch.object(sup_mod, 'spawn_whole_ticket',
                                  return_value=(4243, 'sid')) as whole, \
                mock.patch.object(sup_mod, '_store_record_spawn'):
            consumed = sup._consume_queue_locked()
        self.assertEqual(consumed, {'TST-1'})
        self.assertEqual(whole.call_args.kwargs['tid'], 'TST-1')


# ── 1.7 the transition hook ─────────────────────────────────────────────────

class TransitionHookTest(_Base):
    """Every phase spawn and every terminal asks the hook first."""

    def setUp(self):
        super().setUp()
        self.events = []
        self.sup = self._sup()

        def _hook(tid, step_from, step_to, position):
            self.events.append(('hook', step_to, step_from, position))
            return phase_mod.TRANSITION_ALLOW

        def _spawn_phase(tid, step_id, *a, **kw):
            self.events.append(('spawn', step_id))

        def _spawn_iter(tid, *a, **kw):
            self.events.append(('spawn', phase_mod.PR_ITERATE))

        def _finalize(*a, **kw):
            self.events.append(('terminal',))
            return []

        def _terminal_write(phase, step, outcome, log_file, **kw):
            # The stub lib has no spawn-helper.sh; the line is the helper's.
            with open(log_file, 'a') as fh:
                fh.write(f'2026-11-11T10:00:09Z|{phase}|{step}|'
                         f'{outcome.result}|{outcome.verdict}\n')

        skip = router_step.Inspector(True, 'skip', '', '')
        for target, attr, effect in (
                (phase_mod, 'transition_hook', _hook),
                (phase_mod, 'phase_terminal_write', _terminal_write),
                (self.sup, 'spawn_phase', _spawn_phase),
                (self.sup, 'spawn_pr_iterate', _spawn_iter),
                (sup_mod._orchestration_mod, 'finalize_terminal', _finalize),
                (sup_mod, '_notify_gate_stop', lambda *a, **kw: None)):
            patcher = mock.patch.object(target, attr, side_effect=effect)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = mock.patch.object(router_step, 'inspector',
                                    return_value=skip)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _assert_every_action_was_asked(self, expected_actions):
        """Each spawn or terminal is directly preceded by its hook call."""
        actions = [e for e in self.events if e[0] != 'hook']
        self.assertEqual(actions, expected_actions, self.events)
        for index, event in enumerate(self.events):
            if event[0] == 'hook':
                continue
            self.assertGreater(index, 0, self.events)
            before = self.events[index - 1]
            wanted = (event[1] if event[0] == 'spawn'
                      else phase_mod.TRANSITION_TERMINAL)
            self.assertEqual(before[:2], ('hook', wanted), self.events)

    def _dispatch(self, step_id, **kw):
        return self.sup._dispatch_step_locked(
            TID, step_id, self._table(), str(self.log_file), '', '',
            'dispatched', **kw)

    def _advance(self, step_id, phase, verdict='PASS', exit_code=0):
        def _post_spawn(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write(_post_spawn_lines(phase_arg, verdict))
            return router_step.PostSpawn(True, '', '')

        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_post_spawn):
            self.sup._advance_phase_dispatch_locked(
                TID, self._entry(step_id, phase), exit_code, 'exit')
            self.sup._drain_offlock()

    def _feedback(self, route):
        """A passed review whose feedback check answers `route`."""
        skipped = orchestration.StepResult(
            'auto_merge', orchestration.SKIPPED, 'probe', False, None)
        answer = orchestration.StepResult(
            'pr_feedback_check', orchestration.OK, route, False, 0)
        return (mock.patch.object(orchestration, 'run_auto_merge',
                                  return_value=skipped),
                mock.patch.object(orchestration, 'run_pr_feedback_check',
                                  return_value=answer))

    def test_a_passed_review_is_asked_after_the_work_off_the_lock(self):
        # The merge and the feedback check run with the lock released; the
        # hook is asked when their result is applied, before the spawn.
        merge, check = self._feedback('STEP_5')
        with merge, check:
            self._advance('STEP_4_6', 'PR-REVIEW')
        self._assert_every_action_was_asked([('spawn', 'STEP_5')])
        self.assertEqual(self.events[0][2], 'STEP_4_6')

    def test_a_person_s_comment_spawns_nothing_of_its_own(self):
        # The answer of a pipeline from before the notice-only rule, and
        # old reconcile lines at their cap, change nothing: document.
        with open(self.log_file, 'a') as fh:
            for n in (1, 2, 3):
                fh.write(f'2026-11-11T09:0{n}:00Z|PR-REVIEW|pr-reconcile|'
                         f'done|cycle#{n} reconciled\n')
        merge, check = self._feedback('STEP_5_5')
        with merge, check:
            self._advance('STEP_4_6', 'PR-REVIEW')
        self._assert_every_action_was_asked([('spawn', 'STEP_5')])

    def test_a_closed_pull_request_goes_to_the_report_step(self):
        merge, check = self._feedback('STEP_6')
        not_needed = router_step.RetroCheck(False, (), False, True, '')
        with merge, check, mock.patch.object(
                router_step, 'retro_check', return_value=not_needed):
            self._advance('STEP_4_6', 'PR-REVIEW')
        self._assert_every_action_was_asked([('terminal',)])

    def test_the_reapprove_gate_passes_to_the_re_implement(self):
        with mock.patch.object(phase_mod, 'run_gate_check',
                               return_value=0) as gate:
            self._advance(phase_mod.PR_ITERATE, 'PR-REVIEW', verdict='')
        self.assertEqual(gate.call_args.kwargs['mode'], 'reapprove')
        self._assert_every_action_was_asked([('spawn', 'STEP_4')])

    def test_a_reapprove_hold_spawns_nothing(self):
        with mock.patch.object(phase_mod, 'run_gate_check', return_value=1), \
                mock.patch.object(sup_mod, '_create_phase_dispatch_hold',
                                  return_value='hold:x') as hold:
            self._advance(phase_mod.PR_ITERATE, 'PR-REVIEW', verdict='')
        self._assert_every_action_was_asked([])
        self.assertEqual(hold.call_args.kwargs['resume_step'], 'STEP_4')

    def test_a_reapprove_stop_is_a_terminal(self):
        with mock.patch.object(phase_mod, 'run_gate_check', return_value=2):
            self._advance(phase_mod.PR_ITERATE, 'PR-REVIEW', verdict='')
        self._assert_every_action_was_asked([('terminal',)])

    def test_first_dispatch_of_an_agent_step(self):
        self.assertTrue(self._dispatch('STEP_1'))
        self._assert_every_action_was_asked([('spawn', 'STEP_1')])

    def test_bash_gate_step_then_the_step_it_advances_to(self):
        with mock.patch.object(phase_mod, 'run_gate_check', return_value=0):
            self.assertTrue(self._dispatch('STEP_2_5'))
        self._assert_every_action_was_asked([('spawn', 'STEP_4')])
        # The gate itself was a transition too, asked before it ran.
        self.assertEqual([e[1] for e in self.events if e[0] == 'hook'],
                         ['STEP_2_5', 'STEP_4'])
        self.assertEqual(self.events[1][2], 'STEP_2_5')

    def test_gate_structural_failure_is_a_terminal(self):
        with mock.patch.object(phase_mod, 'run_gate_check', return_value=2):
            self._dispatch('STEP_2_5')
        self._assert_every_action_was_asked([('terminal',)])

    def test_reap_advance(self):
        self._advance('STEP_4', 'IMPLEMENT')
        self._assert_every_action_was_asked([('spawn', 'STEP_4_5')])
        self.assertEqual(self.events[0][2], 'STEP_4')

    def test_verify_retry(self):
        self._advance('STEP_4_5', 'VERIFY', verdict='FAIL', exit_code=1)
        self._assert_every_action_was_asked([('spawn', 'STEP_4')])

    def test_pr_iterate(self):
        self._advance('STEP_4_6', 'PR-REVIEW', verdict='WARN')
        self._assert_every_action_was_asked(
            [('spawn', phase_mod.PR_ITERATE)])

    def test_blocked_review_is_a_terminal(self):
        self._advance('STEP_4_6', 'PR-REVIEW', verdict='FAIL', exit_code=1)
        self._assert_every_action_was_asked([('terminal',)])

    def test_step_6_with_a_retro(self):
        needed = router_step.RetroCheck(True, ('x',), False, True, '')
        with mock.patch.object(router_step, 'retro_check',
                               return_value=needed):
            self._dispatch('STEP_6')
        self._assert_every_action_was_asked([('spawn', 'STEP_6')])

    def test_step_6_without_a_retro_is_a_terminal(self):
        not_needed = router_step.RetroCheck(False, (), False, True, '')
        with mock.patch.object(router_step, 'retro_check',
                               return_value=not_needed):
            self._dispatch('STEP_6')
        self._assert_every_action_was_asked([('terminal',)])

    def test_parked_decision_after_an_inspector(self):
        decision = phase_mod.next_step(
            self._table(), 'STEP_4', None, {}, log_lines=[])
        entry = self._entry('INSPECTOR', 'IMPLEMENT', aux={
            'kind': 'inspector', 'phase': 'IMPLEMENT', 'decision': decision,
            'counters': {}, 'step_from': 'STEP_4'})
        with mock.patch.object(router_step, 'inspector_done'):
            self.sup._advance_phase_dispatch_locked(TID, entry, 0, 'exit')
            self.sup._drain_offlock()
        self._assert_every_action_was_asked([('spawn', 'STEP_4_5')])
        self.assertEqual(self.events[0][2], 'STEP_4')

    def test_position_comes_from_the_store(self):
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_2',
                                       source='dispatch')
        self._dispatch('STEP_4')
        hook = self.events[0]
        self.assertEqual(hook[3], 'STEP_2')
        # No step_from given: the recorded position stands in for it.
        self.assertEqual(hook[2], 'STEP_2')

    def test_a_refusal_spawns_nothing(self):
        with mock.patch.object(phase_mod, 'transition_hook',
                               return_value='deny'):
            self.assertFalse(self._dispatch('STEP_1'))
            with mock.patch.object(phase_mod, 'run_gate_check',
                                   return_value=2):
                self._dispatch('STEP_2_5')
        self.assertEqual(self.events, [])

    def test_a_hook_that_raises_spawns_nothing(self):
        with mock.patch.object(phase_mod, 'transition_hook',
                               side_effect=RuntimeError('boom')):
            self.assertFalse(self._dispatch('STEP_1'))
        self.assertEqual(self.events, [])

    def test_the_default_hook_allows(self):
        self.assertEqual(
            phase_dispatch_default_hook(TID, 'STEP_4', 'STEP_4_5', 'STEP_4'),
            phase_mod.TRANSITION_ALLOW)


# The real hook, captured before any test patches it.
phase_dispatch_default_hook = phase_mod.transition_hook


class PreambleGateStopHookTest(_Base):

    def test_a_preamble_gate_stop_asks_the_hook_before_finalizing(self):
        sup = self._sup()
        result = mock.Mock()
        result.action = sup_mod._preamble_mod.ACTION_GATE_STOP
        result.fields = {'LOG_FILE': str(self.log_file)}
        result.gate_stop_code = 'TICKET_NOT_READY'
        order = []
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result), \
                mock.patch.object(
                    phase_mod, 'transition_hook',
                    side_effect=lambda *a: order.append(('hook', a[2]))
                    or phase_mod.TRANSITION_ALLOW), \
                mock.patch.object(
                    sup_mod._orchestration_mod, 'finalize_terminal',
                    side_effect=lambda *a, **kw: order.append(('terminal',))
                ), \
                mock.patch.object(sup_mod, '_notify_gate_stop'):
            self.assertTrue(sup._dispatch_phase_locked(TID, 'dispatched'))
        self.assertEqual(order, [('hook', phase_mod.TRANSITION_TERMINAL),
                                 ('terminal',)])


# ── 1.8 gate reconcile parity with detect-resume.sh ─────────────────────────

_GATE_PREFIX = (
    '2026-01-01T00:00:00Z|META|schema|info|1\n'
    '2026-01-01T00:00:01Z|APPRAISE|appraise|done|ok\n'
    '2026-01-01T00:00:02Z|EXEC|create-artifact|done|ok\n'
    '2026-01-01T00:00:03Z|GATE|gate|fail|held: complex ticket\n'
)


def _held(cycle):
    return (f'2026-01-01T00:01:0{cycle}Z|GATE|reconcile|done|cycle#{cycle}|'
            f'held: one question is open\n')


class GateReconcileParityTest(unittest.TestCase):
    """`next_step('STEP_3_5')` against `detect-resume.sh` on the same logs:
    clean, held again, and the cap."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.project = Path(self._tmp.name)
        (self.project / 'logs').mkdir()
        (self.project / 'repos').mkdir()
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)
        self.addCleanup(self._tmp.cleanup)

    def _both(self, body):
        log = self.project / 'logs' / f'{TID}-pipeline.log'
        log.write_text(_GATE_PREFIX + body)
        env = dict(os.environ)
        env.update({'CLAUDE_SKILLS_LIB': str(_hermetic.CHECKOUT_LIB),
                    'FLEET_PIPELINE_LOG_DIR': str(self.project / 'logs'),
                    'REPOS_ROOT': str(self.project / 'repos')})
        proc = subprocess.run(['bash', str(DETECT_RESUME), TID],
                              capture_output=True, text=True, timeout=60,
                              cwd=str(self.project), env=env)
        self.assertEqual(proc.returncode, 0, proc.stderr[-400:])
        fields = phase_mod.parse_detect_resume_block(proc.stdout)
        lines = log.read_text().splitlines()
        counters = phase_mod.resolve_loop_counters(lines, {})
        decision = phase_mod.next_step(self.table, 'STEP_3_5', None,
                                       counters, log_lines=lines)
        return fields, counters, decision

    def test_clean(self):
        fields, counters, decision = self._both(
            '2026-01-01T00:01:00Z|GATE|reconcile|done|clean — answers '
            'recorded\n')
        self.assertEqual(fields['RESUME_STEP'], 'STEP_4')
        self.assertEqual(decision.kind, phase_mod.NEXT_ADVANCE)
        self.assertEqual(decision.step_id, fields['RESUME_STEP'])
        self.assertEqual(str(counters['RECONCILE_CYCLE']),
                         fields['RECONCILE_CYCLE'])

    def test_held_again(self):
        fields, counters, decision = self._both(_held(1))
        # A hold, on both sides: detect-resume names it one of its gate-hold
        # resume steps (no approval is recorded in this fixture).
        self.assertIn(fields['RESUME_STEP'], phase_mod.GATE_HOLD_RESUME_STEPS)
        self.assertEqual(decision.kind, phase_mod.NEXT_HOLD)
        self.assertEqual(fields['RECONCILE_CYCLE'], '1')
        self.assertEqual(counters['RECONCILE_CYCLE'], 1)

    def test_cap_reached(self):
        fields, counters, decision = self._both(
            _held(1) + _held(2) + _held(3))
        loop = self.table.loop('STEP_3_5')
        cap = int(loop['max_iterations'])
        # Both sides count three cycles.
        self.assertEqual(int(fields['RECONCILE_CYCLE']), cap)
        self.assertEqual(counters['RECONCILE_CYCLE'], cap)
        # fleetd stops with the table's code; the manual router stops at the
        # same count with the same code (its STEP_3_5 section).
        self.assertEqual(decision.kind, phase_mod.NEXT_TERMINAL)
        self.assertEqual(decision.gate_stop_code, loop['gate_stop_code'])
        skill = ROUTER_SKILL.read_text()
        self.assertIn(f'"{{RECONCILE_CYCLE}}" -ge {cap}', skill)
        self.assertIn(f'META gate-stop fail "{loop["gate_stop_code"]}"',
                      skill)


class GeneratorIgnoresExecutorFieldsTest(unittest.TestCase):
    """Task 1.4: the rendered block does not depend on `fleetd`,
    `tid_first` or `render`."""

    def test_rendered_block_is_the_same_without_the_fields(self):
        gen = TABLE_PATH.parent / 'gen-dispatch-table.py'
        data = json.loads(TABLE_PATH.read_text())
        for step in data['steps']:
            for when in ('pre_dispatch', 'post_dispatch'):
                for item in step.get(when) or []:
                    for key in ('fleetd', 'fleetd_reason', 'fleetd_takeover',
                                'tid_first', 'render', 'fail_log'):
                        item.pop(key, None)
        with tempfile.TemporaryDirectory() as tmp:
            stripped = Path(tmp) / 'table.json'
            stripped.write_text(json.dumps(data))
            with_fields = subprocess.run(
                [sys.executable, str(gen)], capture_output=True, text=True,
                check=True).stdout
            without = subprocess.run(
                [sys.executable, str(gen), '--table', str(stripped)],
                capture_output=True, text=True, check=True).stdout
        self.assertEqual(with_fields, without)
        check = subprocess.run([sys.executable, str(gen), '--check'],
                               capture_output=True, text=True)
        self.assertEqual(check.returncode, 0, check.stderr)



class RunItemsWithTheRealScriptsTest(unittest.TestCase):
    """Design D15: every `run` item of a kind fleetd runs between phases is
    executed with this checkout's script against a fixture log and ticket
    directory. A script that answers with usage, or prints none of the keys
    the item expects, fails here and names the item."""

    KINDS = ('bash', 'flow_trigger')

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = Path(self._tmp.name)
        self.tickets = root / 'tickets'
        (self.tickets / 'logs').mkdir(parents=True)
        (self.tickets / f'{TID}--fixture').mkdir()
        self.repos = root / 'repos'
        self.repos.mkdir()
        self.log = self.tickets / 'logs' / f'{TID}-pipeline.log'
        self.log.write_text(
            '2026-01-01T00:00:00Z|META|schema|info|1\n'
            '2026-01-01T00:00:01Z|IMPLEMENT|implement|done|ok\n')
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)
        self.data = json.loads(TABLE_PATH.read_text())

    def _ctx(self):
        ctx = {'tid': TID, 'LOG_FILE': str(self.log),
               'REPOS_ROOT': str(self.repos), 'cwd': str(self.tickets),
               'generation': 1}
        source = dict(os.environ, FROM_PLANNED='false',
                      FLEET_PIPELINE_LOG_DIR=str(self.tickets / 'logs'))
        ctx['env'] = sup_mod._orchestration_mod.build_item_env(
            ctx, environ=source)
        return ctx

    def test_every_run_item_is_answered_by_its_script(self):
        orch = sup_mod._orchestration_mod
        seen = 0
        for step in self.data['steps']:
            step_id = step.get('step_id')
            for when in ('pre_dispatch', 'post_dispatch'):
                for item in orch.orchestration_items(self.table, step_id,
                                                     when):
                    if (orch.item_executor(item) != orch.EXEC_RUN
                            or item.get('kind') not in self.KINDS):
                        continue
                    name = item.get('script') or item.get('trigger')
                    with self.subTest(step=step_id, item=name):
                        seen += 1
                        runner = (orch.run_flow_trigger
                                  if item['kind'] == 'flow_trigger'
                                  else orch.run_bash_item)
                        result = runner(item, self._ctx(),
                                        lib_dir=_hermetic.CHECKOUT_LIB)
                        self.assertNotEqual(result.status, orch.UNAVAILABLE,
                                            f'{step_id} {name}: {result}')
                        self.assertIsNotNone(result.exit_code,
                                             f'{step_id} {name}: {result}')
        self.assertGreaterEqual(seen, 5)


if __name__ == '__main__':
    unittest.main()
