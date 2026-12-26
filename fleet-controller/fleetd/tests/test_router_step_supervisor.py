"""Supervisor wiring for FLEET_ROUTER_STEP_SHELL (fleetd-shared-router-steps
task 4). Kept out of test_supervisor.py on purpose (design.md decision 7):
every router_step call is stubbed and no worker is ever forked.
"""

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

from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402


def _phase_result_line(phase, verdict, compact=False):
    payload = {'schema_version': 1, 'phase': phase, 'verifier': 'x',
               'claimed_verdict': verdict, 'parse_status': 'ok',
               'parse_error': ''}
    # compact: the key order and separators phase-result-parse.sh's jq -c
    # writes, which the held-BLOCK check matches
    text = json.dumps(payload, separators=(',', ':') if compact else None)
    return f'2026-11-11T10:00:00Z|META|phase-result|info|{text}\n'


class _Base(unittest.TestCase):

    flag = 'true'
    _ANCHOR = ('2026-11-11T10:00:00Z|META|phase-route-anchor|info|'
               'VERIFY attempt=1\n')

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)
        self.log_file = self.state_dir / 'T-1-pipeline.log'
        self.log_file.write_text('')
        env = mock.patch.dict(os.environ, {router_step.FLAG: self.flag})
        env.start()
        self.addCleanup(env.stop)

    def tearDown(self):
        shutil.rmtree(self._tmp.name, ignore_errors=True)

    def _sup(self):
        return sup_mod.Supervisor(state_dir=str(self.state_dir),
                                  pidfile=str(self.state_dir / 'test.pid'))

    def _table(self):
        return phase_mod.DispatchTable.load()

    def _entry(self, step_id, phase, **extra):
        entry = {'phase': phase, 'step_id': step_id,
                 'log_file': str(self.log_file), 'hb_log_file': '',
                 'env_file': '', 'reason': 'dispatched', 'log_line_offset': 0,
                 'generation': 1}
        entry.update(extra)
        return entry


_SKIP = router_step.Inspector(True, 'skip', '', '')


class RetroCheckWiringTest(_Base):

    def test_flag_on_uses_the_script_not_the_port(self):
        decision = router_step.RetroCheck(True, ('VERIFY fail',), False, True, '')
        sup = self._sup()
        with mock.patch.object(router_step, 'retro_check',
                               return_value=decision) as rc, \
                mock.patch.object(phase_mod, 'needs_retro') as port, \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            self.assertTrue(sup._dispatch_step_locked(
                'T-1', 'STEP_6', self._table(), str(self.log_file), 'hb', '',
                'dispatched'))
        rc.assert_called_once_with(str(self.log_file), 'hb')
        port.assert_not_called()
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_6')

    def test_drift_line_is_the_routers_text(self):
        decision = router_step.RetroCheck(False, (), True, True, '')
        sup = self._sup()
        with mock.patch.object(router_step, 'retro_check',
                               return_value=decision), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal'):
            sup._dispatch_step_locked('T-1', 'STEP_6', self._table(),
                                      str(self.log_file), '', '', 'd')
        self.assertIn(f'|META|drift|warn|{sup_mod.RETRO_DRIFT_MSG}',
                      self.log_file.read_text())

    def test_script_missing_finalizes_without_retro(self):
        sup = self._sup()
        with tempfile.TemporaryDirectory() as empty, \
                mock.patch.object(router_step, 'lib_dir_path',
                                  return_value=Path(empty)), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal') as fin, \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._dispatch_step_locked('T-1', 'STEP_6', self._table(),
                                      str(self.log_file), '', '', 'd')
        spawn_phase.assert_not_called()
        self.assertEqual(fin.call_args[0][2], 0)


class PostSpawnAndInspectorWiringTest(_Base):

    def test_post_spawn_runs_before_classification(self):
        # The script's META|phase-result line is what classify_phase reads:
        # a VERIFY PASS claim advances despite a non-zero worker exit.
        def _post_spawn(phase, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write(self._ANCHOR + _phase_result_line('VERIFY', 'PASS'))
            return router_step.PostSpawn(True, '', '')

        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_post_spawn) as ps, \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 1, 'exit')
        self.assertEqual(ps.call_args[0][0], 'VERIFY')
        self.assertEqual(ps.call_args[1]['attempt'], 1)
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_6')

    def test_post_spawn_failure_falls_back_to_the_exit_code_rung(self):
        sup = self._sup()
        with mock.patch.object(
                router_step, 'post_spawn',
                return_value=router_step.PostSpawn(False, '', 'timed out')), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 1, 'exit')
        # No phase-result, exit 1 → fail → retry implement.
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')

    def test_inspector_ready_defers_the_decision_to_the_inspector_reap(self):
        instructions = self.state_dir / 'insp.txt'
        instructions.write_text('inspect it')
        ready = router_step.Inspector(True, 'IMPLEMENT', str(instructions), '')
        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn',
                               return_value=router_step.PostSpawn(True, 'complete', '')), \
                mock.patch.object(router_step, 'inspector', return_value=ready), \
                mock.patch.object(sup, 'spawn_router_aux') as aux_spawn, \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4', 'IMPLEMENT'), 0, 'exit')
        spawn_phase.assert_not_called()
        spawn = aux_spawn.call_args[0][1]
        self.assertEqual(spawn.step_id, router_step.INSPECTOR_STEP_ID)
        self.assertIn('inspect it', spawn.prompt)
        aux = aux_spawn.call_args[1]['aux']
        self.assertEqual(aux['decision'].step_id, 'STEP_4_5')
        # A restart mid-inspector resumes at the next step, not IMPLEMENT.
        position = sup_mod._store_get_position(str(self.state_dir), 'T-1')
        self.assertEqual(position['position'], 'STEP_4_5')

        # The inspector worker is reaped: inspector-done, then the decision.
        entry = self._entry(router_step.INSPECTOR_STEP_ID, 'IMPLEMENT', aux=aux)
        with mock.patch.object(router_step, 'inspector_done') as done, \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('T-1', entry, 0, 'exit')
        self.assertEqual(done.call_args[0][:2], ('IMPLEMENT', 'T-1'))
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_5')

    def test_inspector_spawn_failure_does_not_block_the_advance(self):
        instructions = self.state_dir / 'insp.txt'
        instructions.write_text('x')
        ready = router_step.Inspector(True, 'VERIFY', str(instructions), '')
        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn',
                               return_value=router_step.PostSpawn(True, '', '')), \
                mock.patch.object(router_step, 'inspector', return_value=ready), \
                mock.patch.object(sup, 'spawn_router_aux',
                                  side_effect=sup_mod.SpawnError('no claude')), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 1, 'exit')
        # Decision from the verify outcome alone (no phase-result, exit 1).
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')

    def _advance_verify(self, *lines, exit_code=0):
        def _post_spawn(phase, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write(self._ANCHOR + ''.join(lines))
            return router_step.PostSpawn(True, '', '')

        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), exit_code, 'exit')
        return spawn_phase.call_args[0][1]

    def _advance_verify_after(self, post, written_by_post=''):
        """A VERIFY reap whose worker left an anchor and a PASS record of its
        own in the bracket; `post` is what post-spawn answers."""
        self.log_file.write_text(
            self._ANCHOR + _phase_result_line('VERIFY', 'PASS'))

        def _post_spawn(phase, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write(written_by_post)
            return post

        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 0, 'exit')
        return spawn_phase.call_args[0][1]

    def test_a_verify_whose_post_spawn_failed_is_a_failed_attempt(self):
        failed = router_step.PostSpawn(False, '', 'timeout')
        self.assertEqual(self._advance_verify_after(failed), 'STEP_4')
        self.assertIn('|META|verify-post-spawn|warn|STEP_4_5 post-spawn '
                      'failed: timeout', self.log_file.read_text())

    def _rounds_until_the_cap(self, worker_lines, post, exit_code=0):
        """VERIFY rounds as fleetd runs them: the real `spawn_phase` (only
        the fork is a stand-in), then the reap. The worker writes
        `worker_lines` and nothing else: no VERIFY boundary or terminal
        line and no IMPLEMENT line. Returns (next steps, stops, log)."""
        cap = int((self._table().loop('STEP_4_5') or {})['max_iterations'])
        sup = self._sup()
        table = self._table()
        went, stops = [], []
        for _ in range(cap + 2):
            with mock.patch.object(
                    sup_mod, 'spawn_phase_worker',
                    return_value=(2 ** 22 + 7, 'sess',
                                  mock.Mock(phase='VERIFY'))):
                sup.spawn_phase('T-1', 'STEP_4_5', str(self.log_file),
                                table=table)
            sup._children.remove('T-1')
            offset = len(self.log_file.read_text().splitlines())
            with open(self.log_file, 'a') as fh:
                fh.write(worker_lines)
            with mock.patch.object(router_step, 'post_spawn',
                                   side_effect=post), \
                    mock.patch.object(router_step, 'inspector',
                                      return_value=_SKIP), \
                    mock.patch.object(
                        sup_mod._orchestration_mod, 'finalize_terminal',
                        side_effect=lambda *a, **k: stops.append(a) or []), \
                    mock.patch.object(sup, 'spawn_phase') as spawn_phase:
                sup._advance_phase_dispatch_locked(
                    'T-1', self._entry('STEP_4_5', 'VERIFY',
                                       log_line_offset=offset),
                    exit_code, 'exit')
            if not spawn_phase.called:
                break
            went.append(spawn_phase.call_args[0][1])
        return cap, went, stops, self.log_file.read_text()

    def _assert_ended_at_the_cap(self, cap, went, stops, log):
        self.assertEqual(went, ['STEP_4'] * (cap - 1))
        self.assertEqual(len(stops), 1, stops)
        self.assertEqual(log.count('|VERIFY|verify|waiting|'), cap, log)
        self.assertEqual(log.count('|VERIFY|verify|fail|FAIL'), cap, log)
        self.assertNotIn('|IMPLEMENT|', log)
        self.assertIn('VERIFY_EXHAUSTED', log + repr(stops))
        # The manual router's counter reads the same log the same way.
        script = (Path(__file__).resolve().parents[3] / 'ticket-auto-pipeline'
                  / 'lib' / 'verify-checkpoint.sh')
        env = {k: v for k, v in os.environ.items() if k != 'VERIFY_RESET_MAX'}
        out = subprocess.run(
            ['bash', str(script), 'attempts', str(self.log_file)],
            capture_output=True, text=True, check=True, env=env).stdout
        self.assertEqual(int(out.strip()), cap)

    def test_a_post_spawn_that_keeps_failing_ends_at_the_verify_cap(self):
        """Every round the worker records a PASS of its own and post-spawn
        fails. Each round is a counted attempt, so the cap ends the run."""
        failed = router_step.PostSpawn(False, '', 'timeout')
        self._assert_ended_at_the_cap(*self._rounds_until_the_cap(
            self._ANCHOR + _phase_result_line('VERIFY', 'PASS'),
            lambda *a, **k: failed))

    def _post_records(self, verdict):
        def _post_spawn(phase, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write(self._ANCHOR + _phase_result_line('VERIFY', verdict))
            return router_step.PostSpawn(True, '', '')
        return _post_spawn

    def test_a_verify_that_keeps_failing_ends_at_the_verify_cap(self):
        """The worker writes no line at all. Both ends of every attempt's
        bracket are fleetd's, so each failed verify is counted."""
        for verdict in ('WARN', 'FAIL'):
            with self.subTest(verdict=verdict):
                self.log_file.write_text('')
                self._assert_ended_at_the_cap(*self._rounds_until_the_cap(
                    '', self._post_records(verdict)))

    def test_a_verify_with_no_verdict_ends_at_the_verify_cap(self):
        self._assert_ended_at_the_cap(*self._rounds_until_the_cap(
            '', lambda *a, **k: router_step.PostSpawn(True, '', '')))

    def test_a_workers_own_lines_do_not_hide_a_failed_attempt(self):
        """A worker that writes its own pass line, and a boundary after it,
        changes nothing: fleetd's fail line comes last in every attempt."""
        cap, went, stops, log = self._rounds_until_the_cap(
            '2026-11-11T10:00:00Z|VERIFY|verify|done|PASS\n'
            '2026-11-11T10:00:01Z|VERIFY|verify|waiting|x\n',
            self._post_records('FAIL'))
        self.assertEqual(went, ['STEP_4'] * (cap - 1))
        self.assertEqual(len(stops), 1, stops)
        self.assertIn('VERIFY_EXHAUSTED', log + repr(stops))

    def test_a_passed_verify_gets_its_done_line_and_advances(self):
        cap, went, stops, log = self._rounds_until_the_cap(
            '', self._post_records('PASS'))
        self.assertEqual(went[0], 'STEP_4_6')
        self.assertIn('|VERIFY|verify|done|PASS', log)
        self.assertNotIn('|VERIFY|verify|fail|', log)

    def test_a_failed_attempt_that_cannot_be_logged_ends_the_run(self):
        failed = router_step.PostSpawn(False, '', 'timeout')
        self.log_file.write_text(
            self._ANCHOR + _phase_result_line('VERIFY', 'PASS'))
        sup = self._sup()
        stops = []
        with mock.patch.object(router_step, 'post_spawn',
                               return_value=failed), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(
                    phase_mod, 'phase_terminal_write',
                    side_effect=phase_mod.TerminalWriteError('x')), \
                mock.patch.object(
                    sup_mod._orchestration_mod, 'finalize_terminal',
                    side_effect=lambda *a, **k: stops.append(a) or []), \
                mock.patch('sys.stderr'), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 0, 'exit')
        spawn_phase.assert_not_called()
        self.assertEqual(len(stops), 1, stops)

    def test_a_verify_with_no_record_after_the_anchor_is_a_failed_attempt(self):
        done = router_step.PostSpawn(True, '', '')
        self.assertEqual(
            self._advance_verify_after(done, written_by_post=self._ANCHOR),
            'STEP_4')

    def test_a_verify_pass_that_post_spawn_recorded_advances(self):
        done = router_step.PostSpawn(True, '', '')
        self.assertEqual(self._advance_verify_after(
            done, written_by_post=self._ANCHOR
            + _phase_result_line('VERIFY', 'PASS')), 'STEP_4_6')

    def test_a_clean_verify_exit_with_no_verdict_retries_implement(self):
        # Track 0.5: a VERIFY agent that forgot its PHASE_RESULT block and
        # exited 0 used to reach PR review as 'verify passed'.
        self.assertEqual(self._advance_verify(), 'STEP_4')

    def test_an_optimistic_claim_delta_overrides_a_pass(self):
        # Track 0.5 / rung 5: the bash recompute (claim-delta) beats the
        # agent's own PASS.
        delta = json.dumps({'phase': 'VERIFY', 'direction': 'optimistic'})
        self.assertEqual(self._advance_verify(
            _phase_result_line('VERIFY', 'PASS'),
            f'2026-11-11T10:00:01Z|META|claim-delta|info|{delta}\n'),
            'STEP_4')

    def test_an_aligned_claim_delta_lets_a_pass_through(self):
        delta = json.dumps({'phase': 'VERIFY', 'direction': 'aligned'})
        self.assertEqual(self._advance_verify(
            _phase_result_line('VERIFY', 'PASS'),
            f'2026-11-11T10:00:01Z|META|claim-delta|info|{delta}\n'),
            'STEP_4_6')

    def test_a_verify_block_with_its_hold_stops_for_a_person(self):
        # #1006: it used to reach PR review (BLOCK classified `done`). Now
        # nothing spawns, no gate row is made, the place stays STEP_4_5,
        # and the human-hold intake makes the `human` row from the record.
        hold = json.dumps({'schema_version': 1, 'phase': 'VERIFY',
                           'reason': 'APPROVAL_REQUIRED',
                           'blocks': 'notes.md#Verification-Plan',
                           'supersedes': '',
                           'questions': [{'id': 1, 'text': 'q'}],
                           'parse_status': 'ok', 'parse_error': ''},
                          separators=(',', ':'))

        def _post_spawn(phase, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write('2026-11-11T10:00:00Z|META|phase-route-anchor|info|'
                         'VERIFY attempt=1\n')
                fh.write(_phase_result_line('VERIFY', 'BLOCK', compact=True))
                fh.write(f'2026-11-11T10:00:01Z|META|human-hold|waiting|{hold}\n')
            return router_step.PostSpawn(True, '', '')

        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(sup_mod, '_create_phase_dispatch_hold') as gate, \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 0, 'exit')
        spawn_phase.assert_not_called()
        gate.assert_not_called()
        position = sup_mod._store_get_position(str(self.state_dir), 'T-1')
        self.assertEqual(position['position'], 'STEP_4_5')
        self.assertIsNotNone(
            sup_mod._find_unreleased_human_hold(self.state_dir, 'T-1'))

    def test_a_verify_block_without_a_hold_retries_implement(self):
        self.assertEqual(self._advance_verify(
            _phase_result_line('VERIFY', 'BLOCK')), 'STEP_4')

    def test_non_inspected_phase_runs_no_router_step(self):
        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn') as ps, \
                mock.patch.object(router_step, 'inspector') as insp, \
                mock.patch.object(sup, 'spawn_phase'):
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_2', 'EXEC'), 0, 'exit')
        ps.assert_not_called()
        insp.assert_not_called()


class PrescanWiringTest(_Base):

    def test_stale_repo_spawns_prescan_then_dispatches_the_pending_step(self):
        gates = [router_step.PrescanGate(True, '/r/a', 'a', 'stale', ''),
                 router_step.PrescanGate(True, '', '', '', '')]
        sup = self._sup()
        with mock.patch.object(router_step, 'prescan_gate',
                               side_effect=gates) as gate, \
                mock.patch.object(sup, 'spawn_router_aux') as aux_spawn:
            spawned = sup._router_step_prescan_locked(
                'T-1', 'STEP_1', self._table(), str(self.log_file), '', '',
                'd', '/r', 'develop')
        self.assertTrue(spawned)
        self.assertEqual(gate.call_args[1]['resume_step'], 'STEP_1')
        aux = aux_spawn.call_args[1]['aux']
        self.assertEqual((aux['kind'], aux['pending_step_id']),
                         ('prescan', 'STEP_1'))

        entry = self._entry(router_step.PRESCAN_STEP_ID, 'MAINTENANCE', aux=aux)
        with mock.patch.object(router_step, 'prescan_gate',
                               side_effect=gates[1:]) as gate2, \
                mock.patch.object(router_step, 'prescan_done') as done, \
                mock.patch.object(sup, '_dispatch_step_locked') as dispatch:
            sup._advance_phase_dispatch_locked('T-1', entry, 0, 'exit')
        self.assertEqual(done.call_args[0][:3], ('T-1', 'a', 'stale'))
        self.assertEqual(gate2.call_args[1]['after'], '/r/a')
        self.assertEqual(dispatch.call_args[0][1], 'STEP_1')

    def test_nothing_stale_spawns_nothing(self):
        sup = self._sup()
        with mock.patch.object(router_step, 'prescan_gate',
                               return_value=router_step.PrescanGate(
                                   False, '', '', '', 'failed')), \
                mock.patch.object(sup, 'spawn_router_aux') as aux_spawn:
            self.assertFalse(sup._router_step_prescan_locked(
                'T-1', 'STEP_1', self._table(), str(self.log_file), '', '',
                'd', '/r', ''))
        aux_spawn.assert_not_called()


class FlagOffTest(_Base):

    flag = 'false'

    def test_flag_off_invokes_no_router_step(self):
        sup = self._sup()
        decision = phase_mod.RetroDecision(False, (), False)
        with mock.patch.object(router_step, '_run') as run, \
                mock.patch.object(phase_mod, 'needs_retro',
                                  return_value=decision) as port, \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal'), \
                mock.patch.object(sup, 'spawn_phase'):
            sup._dispatch_step_locked('T-1', 'STEP_6', self._table(),
                                      str(self.log_file), '', '', 'd')
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_6', 'PR-REVIEW'), 1, 'exit')
        port.assert_called_once()
        run.assert_not_called()

    def test_flag_off_verify_runs_only_the_playwright_scrub(self):
        # #819 follow-up: post-spawn (which scrubs) does not run with the
        # flag off, so the scrub runs on its own; nothing else does.
        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn') as ps, \
                mock.patch.object(router_step, 'inspector') as insp, \
                mock.patch.object(
                    router_step, 'playwright_scrub',
                    return_value=router_step.PlaywrightScrub(True, False, '')
                ) as scrub, \
                mock.patch.object(sup, 'spawn_phase'):
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 1, 'exit')
        scrub.assert_called_once_with(str(self.log_file))
        ps.assert_not_called()
        insp.assert_not_called()


class PlaywrightScrubWiringTest(_Base):
    """The supervisor runs `playwright-scrub.sh` after a VERIFY worker
    exactly when `router-step.sh post-spawn` did not (#819 follow-up)."""

    def _reap(self, phase, step_id, post):
        sup = self._sup()
        with mock.patch.object(router_step, 'post_spawn',
                               return_value=post), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(
                    router_step, 'playwright_scrub',
                    return_value=router_step.PlaywrightScrub(True, False, '')
                ) as scrub, \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry(step_id, phase), 1, 'exit')
        return scrub, spawn_phase

    def test_post_spawn_ok_already_scrubbed(self):
        scrub, _ = self._reap('VERIFY', 'STEP_4_5',
                              router_step.PostSpawn(True, '', ''))
        scrub.assert_not_called()

    def test_post_spawn_failure_scrubs_on_its_own(self):
        scrub, spawn_phase = self._reap(
            'VERIFY', 'STEP_4_5', router_step.PostSpawn(False, '', 'timed out'))
        scrub.assert_called_once_with(str(self.log_file))
        # The transition is unchanged: no verdict, exit 1 → retry implement.
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')

    def test_other_phases_never_scrub(self):
        for phase, step in (('IMPLEMENT', 'STEP_4'),
                            ('PR-REVIEW', 'STEP_4_6')):
            with self.subTest(phase=phase):
                scrub, _ = self._reap(
                    phase, step, router_step.PostSpawn(False, '', 'x'))
                scrub.assert_not_called()

    def test_a_raising_scrub_never_fails_the_phase(self):
        sup = self._sup()
        with mock.patch.object(
                router_step, 'post_spawn',
                return_value=router_step.PostSpawn(False, '', 'x')), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=_SKIP), \
                mock.patch.object(router_step, 'playwright_scrub',
                                  side_effect=RuntimeError('boom')), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                'T-1', self._entry('STEP_4_5', 'VERIFY'), 1, 'exit')
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')



class GatePreDispatchTest(_Base):
    """GitHub #912: STEP_2_5 runs its declared pre_dispatch (plan-commit.sh,
    the router's commit of the plan) before gate-check, from the project dir,
    and a failure there never changes the gate's routing."""

    def setUp(self):
        super().setUp()
        (self.state_dir / 'logs').mkdir()
        self.log_file = self.state_dir / 'logs' / 'T-1-pipeline.log'
        self.log_file.write_text('')

    def _dispatch(self, results=None, side_effect=None):
        from fleetd import orchestration
        calls = []

        def run(table, step_id, when, ctx, **kw):
            calls.append(('pre', step_id, when, dict(ctx)))
            if side_effect:
                raise side_effect
            return results or []

        def gate(*a, **kw):
            calls.append(('gate',))
            return 0

        sup = self._sup()
        with mock.patch.object(orchestration, 'run_step_orchestration',
                               side_effect=run), \
                mock.patch.object(phase_mod, 'run_gate_check',
                                  side_effect=gate), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            ok = sup._dispatch_step_locked(
                'T-1', 'STEP_2_5', self._table(), str(self.log_file), 'hb',
                '', 'dispatched')
        return ok, calls, spawn_phase

    def test_plan_commit_runs_before_the_gate_from_the_project_dir(self):
        ok, calls, spawn_phase = self._dispatch()
        self.assertTrue(ok)
        self.assertEqual([c[0] for c in calls], ['pre', 'gate'])
        _, step_id, when, ctx = calls[0]
        self.assertEqual((step_id, when), ('STEP_2_5', 'pre_dispatch'))
        self.assertEqual(ctx['cwd'], str(self.state_dir))
        self.assertEqual(ctx['LOG_FILE'], str(self.log_file))
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')

    def test_a_failing_plan_commit_never_changes_the_routing(self):
        from fleetd import orchestration
        failed = orchestration.StepResult('bash', orchestration.FAILED,
                                          'boom', False, 1)
        for kw in ({'results': [failed]},
                   {'side_effect': RuntimeError('boom')}):
            ok, calls, spawn_phase = self._dispatch(**kw)
            self.assertTrue(ok)
            self.assertIn(('gate',), calls)
            self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')


if __name__ == '__main__':
    unittest.main()
