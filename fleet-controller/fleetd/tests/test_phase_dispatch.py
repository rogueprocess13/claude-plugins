"""
Tests for fleetd's phase-dispatch module (fleetd/phase_dispatch.py).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_phase_dispatch.py -v

What is under test is the part of the design that is easy to get subtly wrong
and expensive to notice:

- The dispatch table is *loaded*, so the real file is what these tests load.
  A test against a hand-written fixture would pass while the shipped table
  drifted, which is the exact failure the canonical file exists to prevent.
- Classification precedence (design.md D12). Each rung is tested where it wins
  AND where a lower rung must not override it, because a precedence bug shows
  up as an occasional wrong verdict, not as a crash.
- The two places the vocabularies diverge: a PR-REVIEW `PASS` becoming the
  router's `OK`, and a `WARN` being a *successful* review that wants another
  iteration rather than a failure.
- That exit 0 is never read as positive evidence — a SIGINT'd headless worker
  exits 0, so trusting it would mark killed phases as passed.
- That the terminal marker really goes through the shared bash writer, in the
  grammar `detect-resume.sh` keys on.
"""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import phase_dispatch  # noqa: E402
from fleetd.phase_dispatch import (  # noqa: E402
    DispatchTable,
    DispatchTableError,
    LOOP_BEARING_PHASES,
    PhaseOutcome,
    TerminalWriteError,
    apply_verifier_overrides,
    classify_phase,
    missing_phase_result,
    verifier_overrides,
    phase_terminal_write,
    route_exit_code,
    router_token,
    PhaseSpawnError,
    build_phase_spawn,
    evaluate_loop,
    LOOP_DISPATCH,
    LOOP_GATE_STOP,
    LOOP_NOT_LOOPED,
    write_spawn_meta,
    write_phase_start_marker,
    DEFAULT_PHASE_FLAGS,
    EXIT_ROUTE_CONTINUE,
    EXIT_ROUTE_GATE_STOP,
    EXIT_ROUTE_RETRY,
    GATE_HOLD_RESUME_STEPS,
    ResumeAdoptError,
    adopt_position_via_detect_resume,
    detect_resume_script_path,
    last_verify_checkpoint,
    last_verify_criterion,
    parse_detect_resume_block,
    resolve_dispatch_position,
    next_step,
    NextStep,
    NEXT_ADVANCE,
    NEXT_TERMINAL,
    NEXT_HOLD,
    PR_ITERATE,
    resolve_ticket_type,
    resolve_ticket_complexity,
    resolve_loop_counters,
    run_gate_check,
    needs_retro,
    RetroDecision,
    RETRO_REASON_GATE_STOP,
    RETRO_REASON_NO_SUCCESS,
    RETRO_REASON_FALLBACK,
    RETRO_REASON_VERIFY_EXHAUSTED,
    RETRO_REASON_VERIFY_FAIL,
)

from fleetd.tests import _hermetic  # noqa: E402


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
DETECT_RESUME_SCRIPT = (
    REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-detect-resume'
    / 'detect-resume.sh'
)


def _phase_result_line(phase='VERIFY', verdict='PASS', parse_status='ok',
                       **extra):
    payload = {
        'schema_version': 1,
        'phase': phase,
        'verifier': 'playwright_uat',
        'claimed_verdict': verdict,
        'parse_status': parse_status,
        'parse_error': '',
    }
    payload.update(extra)
    return f'2026-09-03T10:00:00Z|META|phase-result|info|{json.dumps(payload)}'


class TestDispatchTableLoading(unittest.TestCase):
    """The table is the shipped file, not a fixture."""

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def test_loads_the_shipped_table(self):
        self.assertGreater(len(self.table), 0)
        self.assertIn('STEP_1', self.table)
        self.assertIn('STEP_4_5', self.table)

    def test_alias_step_resolves_to_its_target(self):
        # detect-resume.sh emits either STEP_2_5 or STEP_3 for the gate; both
        # must dispatch identically, and the table says so in two places at
        # once (STEP_2_5.aliases and STEP_3.alias_of). Resolution belongs here,
        # not at every call site.
        self.assertEqual(self.table.get('STEP_3')['step_id'], 'STEP_2_5')

    def test_loop_steps_match_the_declared_counters(self):
        # Every loop-bearing step must name a counter the table also declares.
        # A loop whose counter is not in cycle_counters cannot be resumed,
        # because nothing derives its value from the log.
        for step_id in self.table.loop_steps():
            counter = self.table.loop(step_id).get('counter')
            self.assertIn(counter, self.table.cycle_counters,
                          f'{step_id} loops on undeclared counter {counter!r}')

    def test_unknown_step_is_an_error_not_a_silent_none(self):
        with self.assertRaises(DispatchTableError):
            self.table.get('STEP_NOPE')

    def test_rejects_unsupported_schema_version(self):
        # A supervisor that misreads its own sequencing table is worse than one
        # that refuses to start.
        with self.assertRaises(DispatchTableError):
            DispatchTable({'schema_version': 99, 'steps': [{'step_id': 'X'}]})

    def test_rejects_an_empty_table(self):
        with self.assertRaises(DispatchTableError):
            DispatchTable({'schema_version': 1, 'steps': []})

    def test_missing_file_is_reported_with_its_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(DispatchTableError) as ctx:
                DispatchTable.load(Path(tmp) / 'nope.json')
            self.assertIn('nope.json', str(ctx.exception))


class TestClassificationPrecedence(unittest.TestCase):
    """design.md D12, rung by rung."""

    def test_gate_stop_wins_outright(self):
        lines = [
            _phase_result_line('VERIFY', 'PASS'),
            '2026-09-03T10:01:00Z|META|gate-stop|fail|VERIFY_EXHAUSTED',
        ]
        outcome = classify_phase('VERIFY', lines, exit_code=0)
        self.assertEqual(outcome.result, 'fail')
        self.assertEqual(outcome.source, 'gate-stop')
        self.assertIn('VERIFY_EXHAUSTED', outcome.detail)

    def test_gate_stop_beats_a_passing_claim_regardless_of_order(self):
        # The gate-stop is evidence about the run, not about which line came
        # last. A phase-result written after it must not resurrect the phase.
        lines = [
            '2026-09-03T10:00:00Z|META|gate-stop|fail|APPROVAL_REVOKED',
            _phase_result_line('VERIFY', 'PASS'),
        ]
        self.assertEqual(classify_phase('VERIFY', lines).result, 'fail')

    def test_phase_result_decides_when_parseable(self):
        outcome = classify_phase('VERIFY', [_phase_result_line('VERIFY', 'PASS')])
        self.assertEqual(outcome.result, 'done')
        self.assertEqual(outcome.verdict, 'PASS')
        self.assertEqual(outcome.source, 'phase-result')

    def test_verify_fail_is_a_failure(self):
        outcome = classify_phase('VERIFY', [_phase_result_line('VERIFY', 'FAIL')])
        self.assertEqual(outcome.result, 'fail')
        self.assertEqual(outcome.verdict, 'FAIL')

    def test_verify_block_is_no_pass(self):
        # #1006: it used to classify `done` and reach PR review.
        outcome = classify_phase('VERIFY', [_phase_result_line('VERIFY', 'BLOCK')])
        self.assertEqual(outcome.result, 'fail')
        self.assertEqual(outcome.verdict, 'BLOCK')

    def test_a_verify_warn_is_a_failed_attempt(self):
        outcome = classify_phase('VERIFY', [_phase_result_line('VERIFY', 'WARN')])
        self.assertEqual(outcome.result, 'fail')
        self.assertEqual(outcome.verdict, 'FAIL')

    def test_verify_verdicts_route_as_phase_route_sh_routes_them(self):
        """Every verdict of the enum, through the manual router's script and
        through `classify_phase`: the same result and the same token."""
        script = TICKET_AUTO_LIB / 'phase-route.sh'
        tmp = Path(tempfile.mkdtemp(prefix='fleetd-route-parity-'))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        for verdict in sorted(phase_dispatch._VERDICT_TOKENS):
            with self.subTest(verdict=verdict):
                record = _phase_result_line('VERIFY', verdict)
                log = tmp / f'{verdict}-pipeline.log'
                log.write_text('\n'.join([
                    '2026-09-03T09:59:00Z|VERIFY|verify|waiting|spawned',
                    '2026-09-03T09:59:30Z|META|phase-route-anchor|info|'
                    'VERIFY attempt=1',
                    record]) + '\n')
                proc = subprocess.run(
                    ['bash', str(script), 'VERIFY', str(log)],
                    capture_output=True, text=True, timeout=60)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                bash = dict(line.split('=', 1)
                            for line in proc.stdout.splitlines() if '=' in line)
                outcome = classify_phase('VERIFY', [record])
                self.assertEqual(
                    (outcome.result, outcome.verdict),
                    (bash.get('ROUTE_RESULT'), bash.get('ROUTE_VERDICT')))

    def test_pr_review_pass_becomes_the_router_token_ok(self):
        # The one place the agent's and the router's vocabularies diverge.
        # detect-resume.sh counts OK; emitting PASS here would freeze the
        # PR-review iteration counter.
        outcome = classify_phase(
            'PR-REVIEW', [_phase_result_line('PR-REVIEW', 'PASS')])
        self.assertEqual(outcome.verdict, 'OK')
        self.assertEqual(outcome.result, 'done')

    def test_pr_review_warn_is_success_that_wants_another_iteration(self):
        outcome = classify_phase(
            'PR-REVIEW', [_phase_result_line('PR-REVIEW', 'WARN')])
        self.assertEqual(outcome.result, 'done')
        self.assertEqual(outcome.verdict, 'WARN')

    def test_pr_review_block_is_a_failure(self):
        outcome = classify_phase(
            'PR-REVIEW', [_phase_result_line('PR-REVIEW', 'BLOCK')])
        self.assertEqual(outcome.result, 'fail')

    def test_router_token_mapping_is_identity_everywhere_else(self):
        self.assertEqual(router_token('VERIFY', 'PASS'), 'PASS')
        self.assertEqual(router_token('PR-REVIEW', 'WARN'), 'WARN')
        self.assertEqual(router_token('PR-REVIEW', 'PASS'), 'OK')

    def test_unparseable_claim_fails_closed_rather_than_guessing(self):
        lines = ['2026-09-03T10:00:00Z|META|phase-result|info|{not json']
        outcome = classify_phase('VERIFY', lines, exit_code=0)
        self.assertEqual((outcome.result, outcome.source),
                         ('fail', 'exit-code'))

    def test_invalid_parse_status_is_not_read_as_a_verdict(self):
        # phase-result-parse.sh degrades a rejected block to UNKNOWN rather
        # than dropping it. That record must not be mistaken for a claim.
        lines = [_phase_result_line('VERIFY', 'UNKNOWN', parse_status='invalid')]
        outcome = classify_phase('VERIFY', lines)
        self.assertEqual((outcome.result, outcome.source),
                         ('fail', 'exit-code'))

    def test_the_whole_run_state_is_no_input(self):
        """No usable verdict fails closed; there is no whole-run fallback
        a caller could pass to turn it into a pass."""
        import inspect
        self.assertNotIn('terminal_state',
                         inspect.signature(classify_phase).parameters)

    def test_nonzero_exit_fails_only_when_nothing_authoritative_exists(self):
        outcome = classify_phase('VERIFY', [], exit_code=1)
        self.assertEqual(outcome.result, 'fail')
        self.assertEqual(outcome.source, 'exit-code')

    def test_nonzero_exit_does_not_override_a_passing_claim(self):
        # The agent said it passed and said so in the grammar; a messy exit
        # code is not counter-evidence to that.
        outcome = classify_phase(
            'VERIFY', [_phase_result_line('VERIFY', 'PASS')], exit_code=1)
        self.assertEqual(outcome.result, 'done')

    def test_exit_zero_is_never_positive_evidence(self):
        # A SIGINT'd headless `-p` worker exits 0. Track 0.5: for a
        # loop-bearing phase a clean exit with no verdict is a failure, not a
        # pass — the source records that it rested on nothing.
        outcome = classify_phase('VERIFY', [], exit_code=0)
        self.assertEqual(outcome.result, 'fail')
        self.assertEqual(outcome.source, 'exit-code')
        self.assertIn('no authoritative result', outcome.detail)

    def test_every_loop_bearing_phase_fails_closed_on_a_clean_exit(self):
        for phase in sorted(LOOP_BEARING_PHASES):
            with self.subTest(phase=phase):
                outcome = classify_phase(phase, [], exit_code=0)
                self.assertEqual(outcome.result, 'fail')
                self.assertEqual(outcome.verdict, '')

    def test_an_unknown_claim_with_a_clean_exit_fails_closed(self):
        # What router-step.sh post-spawn records when the agent forgot its
        # PHASE_RESULT block: the record exists, the verdict does not.
        lines = [_phase_result_line('VERIFY', 'UNKNOWN',
                                    parse_status='invalid')]
        outcome = classify_phase('VERIFY', lines, exit_code=0)
        self.assertEqual(outcome.result, 'fail')

    def test_a_non_loop_phase_still_passes_on_a_clean_exit(self):
        # APPRAISE/EXEC/... have no verdict vocabulary; their evidence is
        # checked elsewhere (gate-check.sh), so a clean exit stays 'done'.
        outcome = classify_phase('APPRAISE', [], exit_code=0)
        self.assertEqual(outcome.result, 'done')

    def test_a_verify_with_no_verdict_never_routes_to_pr_review(self):
        table = DispatchTable.load(TABLE_PATH)
        outcome = classify_phase('VERIFY', [], exit_code=0)
        decision = next_step(table, 'STEP_4_5', outcome,
                             {'VERIFY_ATTEMPTS': 1})
        self.assertNotEqual(decision.step_id, 'STEP_4_6')

    def test_non_loop_phase_gets_no_verdict_token(self):
        # APPRAISE has no verdict vocabulary; stamping one on its log line
        # would invent a judgment nobody made.
        self.assertNotIn('APPRAISE', LOOP_BEARING_PHASES)
        outcome = classify_phase(
            'APPRAISE', [_phase_result_line('APPRAISE', 'PASS')])
        self.assertEqual(outcome.verdict, '')


class TestVerifierOverrides(unittest.TestCase):
    """Rung 5: an independent verifier beats the agent's own claim."""

    def test_failed_verifier_overrides_a_passing_claim(self):
        outcome = classify_phase(
            'IMPLEMENT', [_phase_result_line('IMPLEMENT', 'PASS')])
        self.assertEqual(outcome.result, 'done')
        overridden = apply_verifier_overrides(
            outcome, {'return_completeness': False})
        self.assertEqual(overridden.result, 'fail')
        self.assertEqual(overridden.source, 'verifier-override')
        self.assertIn('return_completeness', overridden.detail)

    def test_passing_verifiers_leave_the_outcome_alone(self):
        outcome = PhaseOutcome('done', 'PASS', 'phase-result', 'ok')
        self.assertIs(
            apply_verifier_overrides(outcome, {'return_completeness': True}),
            outcome)

    def test_no_overrides_is_a_no_op(self):
        outcome = PhaseOutcome('done', 'PASS', 'phase-result', 'ok')
        self.assertIs(apply_verifier_overrides(outcome, None), outcome)

    def test_classify_phase_applies_overrides(self):
        # Rung 5 used to be documented but unreachable: classify_phase took
        # `overrides` and ignored it.
        outcome = classify_phase(
            'VERIFY', [_phase_result_line('VERIFY', 'PASS')],
            overrides={'verdict_recompute': False})
        self.assertEqual(outcome.result, 'fail')
        self.assertEqual(outcome.source, 'verifier-override')

    def test_passing_overrides_leave_a_pass_alone(self):
        outcome = classify_phase(
            'VERIFY', [_phase_result_line('VERIFY', 'PASS')],
            overrides={'verdict_recompute': True})
        self.assertEqual(outcome.result, 'done')

    def test_a_gate_stop_is_not_relabelled_by_an_override(self):
        lines = ['2026-09-03T10:01:00Z|META|gate-stop|fail|VERIFY_EXHAUSTED']
        outcome = classify_phase('VERIFY', lines,
                                 overrides={'verdict_recompute': False})
        self.assertEqual(outcome.source, 'gate-stop')


def _claim_delta_line(direction, phase='VERIFY'):
    payload = {'phase': phase, 'claimed_verdict': 'PASS',
               'verified_verdict': 'FAIL', 'direction': direction}
    return f'2026-09-03T10:02:00Z|META|claim-delta|info|{json.dumps(payload)}'


class TestVerifierOverrideSignals(unittest.TestCase):
    """The bash-written independent checks router-step.sh post-spawn leaves
    in the bracket, read back as `classify_phase` overrides."""

    def test_an_optimistic_verify_claim_is_overridden(self):
        self.assertEqual(
            verifier_overrides('VERIFY', [_claim_delta_line('optimistic')]),
            {'verdict_recompute': False})

    def test_an_aligned_verify_claim_is_confirmed(self):
        self.assertEqual(
            verifier_overrides('VERIFY', [_claim_delta_line('aligned')]),
            {'verdict_recompute': True})

    def test_the_last_claim_delta_wins(self):
        lines = [_claim_delta_line('optimistic'), _claim_delta_line('aligned')]
        self.assertEqual(verifier_overrides('VERIFY', lines),
                         {'verdict_recompute': True})

    def test_an_unknown_or_unparseable_delta_says_nothing(self):
        self.assertEqual(
            verifier_overrides('VERIFY', [_claim_delta_line('unknown')]), {})
        self.assertEqual(verifier_overrides(
            'VERIFY', ['2026-09-03T10:02:00Z|META|claim-delta|info|{nope']), {})

    def test_a_return_incomplete_warning_overrides_implement(self):
        line = ('2026-09-03T10:02:00Z|META|gate-warn|info|RETURN_INCOMPLETE '
                '— unchecked boxes (unchecked=2/5, artifact=openspec)')
        self.assertEqual(verifier_overrides('IMPLEMENT', [line]),
                         {'return_completeness': False})

    def test_signals_are_scoped_to_their_own_phase(self):
        line = ('2026-09-03T10:02:00Z|META|gate-warn|info|RETURN_INCOMPLETE '
                '— x')
        self.assertEqual(verifier_overrides('VERIFY', [line]), {})
        self.assertEqual(
            verifier_overrides('IMPLEMENT', [_claim_delta_line('optimistic')]),
            {})

    def test_no_signal_is_no_override(self):
        self.assertEqual(verifier_overrides('VERIFY', []), {})
        self.assertEqual(verifier_overrides('APPRAISE', []), {})


class TestMissingPhaseResultInstrumentation(unittest.TestCase):
    """The fallback is quiet; the miss is still counted."""

    def test_absent_block_on_a_loop_phase_is_a_miss(self):
        self.assertTrue(missing_phase_result('VERIFY', []))

    def test_unknown_verdict_is_a_miss(self):
        lines = [_phase_result_line('VERIFY', 'UNKNOWN', parse_status='invalid')]
        self.assertTrue(missing_phase_result('VERIFY', lines))

    def test_valid_block_is_not_a_miss(self):
        self.assertFalse(
            missing_phase_result('VERIFY', [_phase_result_line('VERIFY', 'PASS')]))

    def test_non_loop_phase_can_never_miss(self):
        # APPRAISE is not asked for a phase-result, so counting its absence
        # would make the miss-rate metric meaningless.
        self.assertFalse(missing_phase_result('APPRAISE', []))


class TestExitCodeRouting(unittest.TestCase):

    def test_done_continues(self):
        outcome = PhaseOutcome('done', 'PASS', 'phase-result', 'ok')
        self.assertEqual(route_exit_code(0, outcome)[0], EXIT_ROUTE_CONTINUE)

    def test_failed_loop_phase_retries(self):
        outcome = PhaseOutcome('fail', 'FAIL', 'phase-result', 'uat failed')
        route, _ = route_exit_code(0, outcome, loop_bearing=True)
        self.assertEqual(route, EXIT_ROUTE_RETRY)

    def test_failed_non_loop_phase_gate_stops(self):
        outcome = PhaseOutcome('fail', '', 'exit-code', 'exit 1')
        route, _ = route_exit_code(1, outcome, loop_bearing=False)
        self.assertEqual(route, EXIT_ROUTE_GATE_STOP)


class TestTerminalWrite(unittest.TestCase):
    """design.md D13 — one writer of the line grammar, two callers."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.log = Path(self._tmp.name) / 'CRE-1-pipeline.log'
        self.log.write_text('2026-09-03T09:00:00Z|META|schema|info|1\n')

    def tearDown(self):
        self._tmp.cleanup()

    def test_writes_the_grammar_detect_resume_keys_on(self):
        outcome = PhaseOutcome('done', 'PASS', 'phase-result', '3/3 criteria')
        phase_terminal_write('VERIFY', 'verify', outcome, self.log,
                             lib_dir=TICKET_AUTO_LIB)
        written = self.log.read_text()
        self.assertIn('|VERIFY|verify|done|PASS — 3/3 criteria', written)

    def test_fail_outcome_writes_a_fail_terminal(self):
        outcome = PhaseOutcome('fail', '', 'gate-stop', 'VERIFY_EXHAUSTED')
        phase_terminal_write('VERIFY', 'verify', outcome, self.log,
                             lib_dir=TICKET_AUTO_LIB)
        self.assertIn('|VERIFY|verify|fail|VERIFY_EXHAUSTED',
                      self.log.read_text())

    def test_missing_helper_is_reported_not_swallowed(self):
        # Silently skipping the write would leave the bracket open forever and
        # look identical to fleetd having died mid-phase.
        outcome = PhaseOutcome('done', '', 'phase-result', 'ok')
        with tempfile.TemporaryDirectory() as empty:
            with self.assertRaises(TerminalWriteError):
                phase_terminal_write('VERIFY', 'verify', outcome, self.log,
                                     lib_dir=empty)


if __name__ == '__main__':
    unittest.main()


class TestForeignRunInterlock(unittest.TestCase):
    """Task 4.19 — staying out of a session fleetd does not own.

    The line these tests defend is between a *foreign run* and an *orphan*.
    Both look like an open bracket with no fleetd worker; only the activity
    log tells them apart, and getting it wrong in one direction interleaves
    two orchestrators on one Linear issue while getting it wrong in the other
    stops fleetd recovering from any crash at all.
    """

    NOW = 1_760_000_000.0

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.activity = Path(self._tmp.name) / 'CRE-5-activity.log'

    def tearDown(self):
        self._tmp.cleanup()

    def _activity(self, seconds_ago):
        from datetime import datetime, timezone
        stamp = datetime.fromtimestamp(self.NOW - seconds_ago, timezone.utc)
        self.activity.write_text(
            stamp.strftime('%Y-%m-%dT%H:%M:%SZ') + '|IMPLEMENT|Edit\n')
        return self.activity

    OPEN = ['2026-09-03T09:00:00Z|IMPLEMENT|implement|waiting|Agent launched']
    CLOSED = OPEN + ['2026-09-03T09:20:00Z|IMPLEMENT|implement|done|ok']

    def test_a_live_foreign_session_is_detected(self):
        found = phase_dispatch.detect_foreign_run(
            'CRE-5', self.OPEN, self._activity(30), False, now=self.NOW)
        self.assertTrue(found.detected)
        self.assertEqual(found.reason, phase_dispatch.FOREIGN_ACTIVE_RUN)
        self.assertEqual(found.age_secs, 30)

    def test_a_stale_activity_log_is_an_orphan_not_a_foreign_run(self):
        # The distinction the whole design rests on. Treating this as foreign
        # would stop reconciliation recovering from any crash.
        found = phase_dispatch.detect_foreign_run(
            'CRE-5', self.OPEN, self._activity(4000), False, now=self.NOW)
        self.assertFalse(found.detected)
        self.assertIn('stale', found.detail)

    def test_fleetds_own_worker_is_never_foreign(self):
        found = phase_dispatch.detect_foreign_run(
            'CRE-5', self.OPEN, self._activity(5), True, now=self.NOW)
        self.assertFalse(found.detected)

    def test_a_resolved_bracket_is_not_a_run_in_progress(self):
        found = phase_dispatch.detect_foreign_run(
            'CRE-5', self.CLOSED, self._activity(5), False, now=self.NOW)
        self.assertFalse(found.detected)
        self.assertIn('no open bracket', found.detail)

    def test_a_missing_activity_log_does_not_block_dispatch(self):
        # A ticket a human started before the activity hook existed, or on a
        # host where it never fired, must not be permanently undispatchable.
        found = phase_dispatch.detect_foreign_run(
            'CRE-5', self.OPEN, '/nonexistent/CRE-5-activity.log', False,
            now=self.NOW)
        self.assertFalse(found.detected)

    def test_open_bracket_is_read_from_the_last_bracket_line_only(self):
        # A log carrying an older unresolved bracket followed by a resolved
        # one is not open. Counting waiting-vs-terminal totals would say it is,
        # and legacy zombie brackets make that common.
        lines = [
            '2026-09-03T08:00:00Z|APPRAISE|appraise|waiting|zombie',
            '2026-09-03T09:00:00Z|IMPLEMENT|implement|waiting|Agent launched',
            '2026-09-03T09:20:00Z|IMPLEMENT|implement|done|ok',
        ]
        self.assertFalse(phase_dispatch.has_open_bracket(lines))
        self.assertTrue(phase_dispatch.has_open_bracket(lines[:2]))

    def test_a_skip_terminal_also_closes_a_bracket(self):
        lines = self.OPEN + [
            '2026-09-03T09:20:00Z|IMPLEMENT|implement|skip|nothing to do']
        self.assertFalse(phase_dispatch.has_open_bracket(lines))

    def test_the_window_is_configurable(self):
        os.environ['FLEET_FOREIGN_ACTIVITY_SECS'] = '60'
        try:
            self.assertEqual(phase_dispatch.foreign_activity_window_secs(), 60)
            found = phase_dispatch.detect_foreign_run(
                'CRE-5', self.OPEN, self._activity(120), False, now=self.NOW)
            self.assertFalse(found.detected)
        finally:
            os.environ.pop('FLEET_FOREIGN_ACTIVITY_SECS', None)

    def test_a_nonsense_window_falls_back_to_the_default(self):
        os.environ['FLEET_FOREIGN_ACTIVITY_SECS'] = 'soon'
        try:
            self.assertEqual(
                phase_dispatch.foreign_activity_window_secs(),
                phase_dispatch.DEFAULT_FOREIGN_ACTIVITY_SECS)
        finally:
            os.environ.pop('FLEET_FOREIGN_ACTIVITY_SECS', None)


class TestBracketOpen(unittest.TestCase):
    """Task 4.12 — the opening half, through the same shared bash writer."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.log = Path(self._tmp.name) / 'CRE-7-pipeline.log'
        self.log.write_text('2026-09-03T09:00:00Z|META|schema|info|1\n')

    def tearDown(self):
        self._tmp.cleanup()

    def test_opens_the_bracket_and_names_the_model(self):
        model = phase_dispatch.phase_bracket_open(
            'verify', 'Verify', 'CRE-7', self.log,
            description='verify agent', model='claude-opus-5',
            lib_dir=TICKET_AUTO_LIB)
        written = self.log.read_text()
        self.assertEqual(model, 'claude-opus-5')
        self.assertIn('|VERIFY|verify|waiting|Agent launched — verify agent',
                      written)
        self.assertIn('"model":"claude-opus-5"', written)

    def test_a_second_open_of_the_same_bracket_is_suppressed(self):
        for _ in range(2):
            phase_dispatch.phase_bracket_open('VERIFY', 'verify', 'CRE-7',
                                              self.log,
                                              lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(self.log.read_text().count('|VERIFY|verify|waiting|'),
                         1)

    def test_missing_helper_is_reported_not_swallowed(self):
        # A silently unopened bracket looks exactly like a phase that never
        # started, which is what the zombie detector and resume both read.
        with tempfile.TemporaryDirectory() as empty:
            with self.assertRaises(phase_dispatch.BracketOpenError):
                phase_dispatch.phase_bracket_open('VERIFY', 'verify', 'CRE-7',
                                                  self.log, lib_dir=empty)


class TestLivenessHeartbeat(unittest.TestCase):
    """The watchdog replacement — a checked fact, not a scheduled assertion."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.hb = Path(self._tmp.name) / 'CRE-8-heartbeat.log'
        self.hb.write_text('2026-09-03T09:00:00Z|META|schema|info|2|{}\n')

    def tearDown(self):
        self._tmp.cleanup()

    def test_writes_the_line_fleet_detect_reads_for_a_live_worker(self):
        wrote = phase_dispatch.phase_liveness_heartbeat(
            'CRE-8', 'verify', self.hb, os.getpid())
        self.assertTrue(wrote)
        # fleet-detect.sh:411 greps exactly this shape for its heartbeat
        # liveness dimension; a phase-dispatched ticket emitting nothing at
        # all would cross FLEET_STALL_WARN_SECS while running perfectly.
        self.assertIn('|watchdog|alive|', self.hb.read_text())

    def test_a_dead_worker_produces_no_line(self):
        # Emitting liveness on a schedule rather than on a check would assert
        # the very thing the line is supposed to measure.
        dead = 2 ** 22 - 1
        wrote = phase_dispatch.phase_liveness_heartbeat(
            'CRE-8', 'verify', self.hb, dead)
        self.assertFalse(wrote)
        self.assertNotIn('|watchdog|alive|', self.hb.read_text())

    def test_a_recycled_pid_is_not_alive(self):
        # Same start-ticks guard spawn-helper.sh and detect-resume.sh use: the
        # pid exists, but it is not the process that was forked.
        wrote = phase_dispatch.phase_liveness_heartbeat(
            'CRE-8', 'verify', self.hb, os.getpid(), start_ticks='1')
        self.assertFalse(wrote)

    def test_no_heartbeat_file_is_not_an_error(self):
        self.assertFalse(
            phase_dispatch.phase_liveness_heartbeat('CRE-8', 'verify', '',
                                                    os.getpid()))


class TestReturnCapture(unittest.TestCase):
    """The phase-result channel's input on the automated path."""

    def test_json_envelope_is_unwrapped_to_the_result_text(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-verify-gen1.json'
            out.write_text(json.dumps({
                'type': 'result', 'is_error': False,
                'result': '=== PHASE_RESULT ===\nVERDICT: PASS\n',
            }))
            self.assertIn('VERDICT: PASS',
                          phase_dispatch.worker_return_text(out))
            self.assertNotIn('"is_error"',
                             phase_dispatch.worker_return_text(out))

    def test_a_non_json_capture_falls_back_to_its_raw_text(self):
        # A truncated capture still carries a readable tail, and a
        # phase-result block that survives there beats none.
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-verify-gen1.json'
            out.write_text('{"result": "half a jso')
            self.assertIn('half a jso', phase_dispatch.worker_return_text(out))

    def test_a_missing_capture_is_empty_not_an_error(self):
        self.assertEqual(
            phase_dispatch.worker_return_text('/nonexistent/x.json'), '')

    def test_capture_writes_the_file_phase_result_parse_reads(self):
        with tempfile.TemporaryDirectory() as tmp:
            cwd = os.getcwd()
            os.chdir(tmp)
            try:
                ok = phase_dispatch.capture_phase_return(
                    'CRE-9', 'VERIFY', 'the agent said this',
                    lib_dir=TICKET_AUTO_LIB)
                self.assertTrue(ok)
                captured = Path(tmp) / 'logs' / 'CRE-9-verify-agent.log'
                self.assertTrue(captured.is_file())
                self.assertIn('the agent said this', captured.read_text())
            finally:
                os.chdir(cwd)


FIXTURES_DIR = Path(__file__).resolve().parent / 'fixtures'


class TestNdjsonReturnCapture(unittest.TestCase):
    """Inc 0 (agent-observer): `worker_return_text` on stream-json NDJSON.

    Fixtures are real `claude -p --output-format stream-json --verbose`
    captures (see `fixtures/README.md`) — not hand-written — so a change to
    the CLI's actual frame shape would show up here rather than only in a
    synthetic fixture that quietly drifted from reality.
    """

    def test_ndjson_fixture_extracts_the_same_result_as_single_object_json(self):
        ndjson_path = FIXTURES_DIR / 'stream-json-bash-exit3.ndjson'
        ndjson_result = phase_dispatch.worker_return_text(ndjson_path)

        with tempfile.TemporaryDirectory() as tmp:
            single = Path(tmp) / 'equivalent.json'
            single.write_text(json.dumps({'type': 'result', 'result': 'DONE'}))
            single_result = phase_dispatch.worker_return_text(single)

        self.assertEqual(ndjson_result, 'DONE')
        self.assertEqual(ndjson_result, single_result)

    def test_a_trailing_non_result_line_after_result_does_not_break_extraction(self):
        # This fixture's `result` frame is followed by a `hook_response`-class
        # line (design.md E5) — `result` is not always the last line.
        ndjson_path = FIXTURES_DIR / 'stream-json-bash-ok-with-hook-events.ndjson'
        self.assertEqual(
            phase_dispatch.worker_return_text(ndjson_path), 'DONE')

    def test_last_result_line_wins_when_multiple_are_present(self):
        raw = '\n'.join([
            json.dumps({'type': 'result', 'result': 'FIRST'}),
            json.dumps({'type': 'system'}),
            json.dumps({'type': 'result', 'result': 'LAST'}),
        ])
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-verify-gen1.ndjson'
            out.write_text(raw)
            self.assertEqual(phase_dispatch.worker_return_text(out), 'LAST')

    def test_unparseable_line_is_skipped_not_fatal(self):
        raw = '\n'.join([
            'not json at all',
            json.dumps({'type': 'result', 'result': 'DONE'}),
        ])
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-verify-gen1.ndjson'
            out.write_text(raw)
            self.assertEqual(phase_dispatch.worker_return_text(out), 'DONE')

    def test_no_result_line_falls_back_to_raw_text(self):
        raw = '\n'.join([
            json.dumps({'type': 'assistant', 'result': None}),
            json.dumps({'type': 'system'}),
        ])
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-verify-gen1.ndjson'
            out.write_text(raw)
            self.assertEqual(phase_dispatch.worker_return_text(out), raw)


class TestWorkerCostUsd(unittest.TestCase):
    """fleet-cost-events: cost extraction from a worker's stdout envelope."""

    def test_a_valid_envelope_yields_a_float(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-gen1.json'
            out.write_text(json.dumps({
                'type': 'result', 'total_cost_usd': 0.4321,
            }))
            self.assertEqual(phase_dispatch.worker_cost_usd(out), 0.4321)

    def test_non_json_content_yields_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-gen1.json'
            out.write_text('not json at all')
            self.assertIsNone(phase_dispatch.worker_cost_usd(out))

    def test_missing_field_yields_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-gen1.json'
            out.write_text(json.dumps({'type': 'result'}))
            self.assertIsNone(phase_dispatch.worker_cost_usd(out))

    def test_missing_file_yields_none(self):
        self.assertIsNone(
            phase_dispatch.worker_cost_usd('/nonexistent/CRE-9-gen1.json'))

    def test_ndjson_envelope_yields_the_terminal_frames_cost(self):
        # Agent Observer: a phase worker spawned under FLEET_OBSERVER_ENABLE
        # writes stream-json, so this must not silently regress to None.
        raw = '\n'.join([
            json.dumps({'type': 'assistant'}),
            json.dumps({'type': 'result', 'total_cost_usd': 0.99}),
        ])
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-verify-gen1.ndjson'
            out.write_text(raw)
            self.assertEqual(phase_dispatch.worker_cost_usd(out), 0.99)

    def test_ndjson_with_no_result_line_yields_none(self):
        raw = json.dumps({'type': 'assistant'})
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-verify-gen1.ndjson'
            out.write_text(raw + '\n' + json.dumps({'type': 'system'}))
            self.assertIsNone(phase_dispatch.worker_cost_usd(out))

    def test_non_numeric_value_yields_none(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / 'CRE-9-gen1.json'
            out.write_text(json.dumps({'total_cost_usd': 'oops'}))
            self.assertIsNone(phase_dispatch.worker_cost_usd(out))

    def test_capture_is_fail_soft_when_the_helper_is_absent(self):
        with tempfile.TemporaryDirectory() as empty:
            self.assertFalse(phase_dispatch.capture_phase_return(
                'CRE-9', 'VERIFY', 'x', lib_dir=empty))


class TestPhaseSpawnConstruction(unittest.TestCase):
    """Task 4.4 — turning a table row into a `claude -p` invocation.

    The prompt is asserted against the real table rather than a fixture for
    the same reason as the loading tests: a fixture would keep passing while
    the shipped `instructions` changed underneath it.
    """

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def test_prompt_is_a_slash_command_for_the_step_s_skill(self):
        spawn = build_phase_spawn(self.table, 'STEP_1', 'CRE-9', '/w/log')
        self.assertTrue(spawn.prompt.startswith(
            '/ticket-auto-pipeline:ticket-appraise CRE-9 '))
        self.assertEqual(spawn.phase, 'APPRAISE')
        self.assertEqual(spawn.step, 'appraise')

    def test_agent_is_carried_from_the_table(self):
        spawn = build_phase_spawn(self.table, 'STEP_1', 'CRE-9', '/w/log')
        self.assertEqual(spawn.agent,
                          'ticket-auto-pipeline:ticket-appraise-agent')

    def test_agent_is_none_for_a_step_with_no_dedicated_type(self):
        spawn = build_phase_spawn(self.table, PR_ITERATE, 'CRE-9', '/w/log')
        self.assertIsNone(spawn.agent)

    def test_extra_flags_from_the_table_are_used_verbatim(self):
        spawn = build_phase_spawn(self.table, 'STEP_4', 'CRE-9', '/w/log')
        self.assertIn('--from-auto --mode extract', spawn.prompt)

    def test_steps_without_extra_flags_get_the_router_default(self):
        spawn = build_phase_spawn(self.table, 'STEP_1', 'CRE-9', '/w/log')
        self.assertIn(f'CRE-9 {DEFAULT_PHASE_FLAGS}', spawn.prompt)

    def test_from_step_is_appended_as_the_router_appends_it(self):
        spawn = build_phase_spawn(self.table, 'STEP_1', 'CRE-9', '/w/log',
                                  from_step='step-3')
        self.assertIn('--from-step step-3', spawn.prompt)

    def test_no_from_step_means_no_flag(self):
        spawn = build_phase_spawn(self.table, 'STEP_1', 'CRE-9', '/w/log')
        self.assertNotIn('--from-step', spawn.prompt)

    def test_attempt_expression_is_resolved_to_a_literal(self):
        """The agent must never receive an unevaluated `$((… + 1))`."""
        spawn = build_phase_spawn(
            self.table, 'STEP_4_5', 'CRE-9', '/w/log',
            counters={'VERIFY_ATTEMPTS': 1})
        self.assertIn('PHASE_RESULT_ATTEMPT=2', spawn.prompt)
        self.assertNotIn('$((', spawn.prompt)
        self.assertNotIn('{VERIFY_ATTEMPTS}', spawn.prompt)

    def test_iteration_counter_is_resolved_for_pr_review(self):
        spawn = build_phase_spawn(
            self.table, 'STEP_4_6', 'CRE-9', '/w/log',
            counters={'ITERATION': 2})
        self.assertIn('PHASE_RESULT_ATTEMPT=3', spawn.prompt)
        self.assertNotIn('$((', spawn.prompt)

    def test_log_paths_become_real_environment_not_prompt_exports(self):
        """Task 4.16 — a value fleetd owns is configured, not requested.

        The router has to ask the agent to `export LOG_FILE=…` because it
        cannot set another process's environment. fleetd forks the phase, so
        it can — and a real env var cannot be half-applied the way a sourced
        env file swallowed by `|| true` can.
        """
        spawn = build_phase_spawn(
            self.table, 'STEP_1', 'CRE-9', '/w/logs/CRE-9-pipeline.log',
            hb_log_file='/w/logs/CRE-9-hb.log',
            claude_log_file='/tmp/CRE-9-claude.log')
        self.assertEqual(spawn.env['TAP_LOG'], '/w/logs/CRE-9-pipeline.log')
        self.assertEqual(spawn.env['HB_LOG_FILE'], '/w/logs/CRE-9-hb.log')
        self.assertEqual(spawn.env['CLAUDE_LOG_FILE'], '/tmp/CRE-9-claude.log')
        self.assertEqual(spawn.env['HUSKY'], '0')
        self.assertNotIn('export LOG_FILE', spawn.prompt)

    def test_pipeline_log_is_never_exported_as_bare_log_file(self):
        """GitHub #575 — Spring Boot maps a LOG_FILE env var to
        logging.file.name, so a worker's `mvn test` appended its application
        log to the pipeline log. Neither spawn builder may set it."""
        log = '/w/logs/TST-9-pipeline.log'
        for spawn in (
                build_phase_spawn(self.table, 'STEP_1', 'TST-9', log),
                build_phase_spawn(self.table, PR_ITERATE, 'TST-9', log)):
            self.assertNotIn('LOG_FILE', spawn.env)
            self.assertEqual(spawn.env['TAP_LOG'], log)

    def test_phase_identity_is_in_the_environment(self):
        spawn = build_phase_spawn(self.table, 'STEP_4_5', 'CRE-9', '/w/log')
        self.assertEqual(spawn.env['FLEET_PHASE'], 'VERIFY')
        self.assertEqual(spawn.env['FLEET_STEP'], 'verify')
        self.assertEqual(spawn.env['FLEET_DISPATCH_STEP_ID'], 'STEP_4_5')
        self.assertEqual(spawn.env['FLEET_TICKET_ID'], 'CRE-9')

    def test_attempt_is_stamped_into_the_environment(self):
        spawn = build_phase_spawn(self.table, 'STEP_4_5', 'CRE-9', '/w/log',
                                  attempt=2)
        self.assertEqual(spawn.env['PHASE_RESULT_ATTEMPT'], '2')

    def test_no_attempt_means_no_variable(self):
        spawn = build_phase_spawn(self.table, 'STEP_4_5', 'CRE-9', '/w/log')
        self.assertNotIn('PHASE_RESULT_ATTEMPT', spawn.env)

    def test_extra_env_overrides_defaults(self):
        spawn = build_phase_spawn(self.table, 'STEP_1', 'CRE-9', '/w/log',
                                  extra_env={'REPOS_ROOT': '/repos'})
        self.assertEqual(spawn.env['REPOS_ROOT'], '/repos')

    def test_loop_bearing_flag_comes_from_the_table(self):
        self.assertTrue(
            build_phase_spawn(self.table, 'STEP_4_5', 'C-1', '/l').loop_bearing)
        self.assertFalse(
            build_phase_spawn(self.table, 'STEP_1', 'C-1', '/l').loop_bearing)

    def test_the_gate_alias_is_not_spawnable(self):
        """STEP_3 resolves to a bash gate, which has no agent to spawn."""
        with self.assertRaises(PhaseSpawnError):
            build_phase_spawn(self.table, 'STEP_3', 'CRE-9', '/w/log')

    def test_every_agent_step_in_the_table_can_be_built(self):
        """Drift guard: a new agent step must not need new code here."""
        built = 0
        for step_id in self.table.step_ids():
            step = self.table.get(step_id)
            if not (step.get('spawn') or {}).get('skill'):
                continue
            spawn = build_phase_spawn(self.table, step_id, 'CRE-1', '/w/log')
            self.assertTrue(spawn.prompt.startswith('/'))
            self.assertTrue(spawn.phase, f'{step_id} has no phase')
            built += 1
        self.assertGreaterEqual(built, 6)


class TestHookIdentityFiles(unittest.TestCase):
    """Task 4.13 / D15 — the files every identity-resolving hook reads.

    Under the router these are written by `spawn_agent_pre` and
    `token-tracker-start.sh`. Neither runs for a fleetd-dispatched phase, so
    fleetd writes them — in the same shape, so the hooks need no change.
    """

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)
        self.tmp = tempfile.mkdtemp()
        self.spawn = build_phase_spawn(
            self.table, 'STEP_4_5', 'CRE-9', '/w/logs/CRE-9-pipeline.log',
            hb_log_file='/w/logs/CRE-9-hb.log', attempt=2)

    def _meta(self, **kw):
        path = write_spawn_meta('CRE-9', self.spawn, 'sess-abc',
                                meta_dir=self.tmp, **kw)
        return dict(
            line.split('=', 1)
            for line in path.read_text().splitlines() if '=' in line
        )

    def test_session_id_is_the_field_hooks_match_on(self):
        self.assertEqual(self._meta()['SESSION_ID'], 'sess-abc')

    def test_phase_and_log_file_come_from_the_spawn(self):
        fields = self._meta()
        self.assertEqual(fields['PHASE'], 'VERIFY')
        self.assertEqual(fields['STEP'], 'verify')
        self.assertEqual(fields['TICKET_ID'], 'CRE-9')
        self.assertEqual(fields['LOG_FILE'], '/w/logs/CRE-9-pipeline.log')
        self.assertEqual(fields['HB_LOG_FILE'], '/w/logs/CRE-9-hb.log')

    def test_spawned_by_marks_the_file_as_fleetd_written(self):
        """The discriminator that keeps a phase from being counted twice.

        Without it both SubagentStop (the phase agent's own subagents) and
        Stop (the phase session itself) match this file.
        """
        self.assertEqual(self._meta()['SPAWNED_BY'], 'fleetd')

    def test_attempt_is_carried_for_the_agent_to_read(self):
        self.assertEqual(self._meta()['ATTEMPT'], '2')

    def test_model_defaults_to_the_environment(self):
        fields = self._meta(model='claude-test-model')
        self.assertEqual(fields['MODEL'], 'claude-test-model')

    def test_filename_matches_what_the_hooks_glob(self):
        path = write_spawn_meta('CRE-9', self.spawn, 's', meta_dir=self.tmp)
        self.assertEqual(path.name, 'ticket-auto-CRE-9-spawn-meta.txt')

    def test_start_marker_matches_the_hook_s_find_pattern(self):
        """`token-tracker.sh` finds this by name; the shape is the contract."""
        path = write_phase_start_marker('CRE-9', 'VERIFY', meta_dir=self.tmp)
        self.assertTrue(path.name.startswith('ticket-auto-CRE-9-start-VERIFY-'))
        self.assertTrue(path.name.endswith('.ts'))
        self.assertGreater(int(path.read_text()), 0)


class TestScratchDirParity(unittest.TestCase):
    """GitHub #619 — fleetd and ticket-tmp.sh resolve the same scratch dir.

    fleetd writes spawn-meta and start stamps that the bash hooks read, and a
    worker's skill prose sources its env file through ticket-env.sh. If the
    two derivations ever disagree, hooks silently find nothing. This runs the
    real bash helper and compares, for the override, for the uid default, and
    for each refusal.
    """

    LIB = (Path(__file__).resolve().parents[3] / 'ticket-auto-pipeline'
           / 'lib' / 'ticket-tmp.sh')

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)

    def _bash(self, override, *args):
        env = {k: v for k, v in os.environ.items() if k != 'TICKET_TMP_DIR'}
        if override is not None:
            env['TICKET_TMP_DIR'] = str(override)
        r = subprocess.run(['bash', str(self.LIB), *args], env=env,
                           capture_output=True, text=True)
        return r.returncode, r.stdout.strip()

    def _py(self, override):
        saved = os.environ.pop('TICKET_TMP_DIR', None)
        try:
            if override is not None:
                os.environ['TICKET_TMP_DIR'] = str(override)
            try:
                return 0, str(phase_dispatch.ticket_tmp_dir())
            except OSError:
                return 1, ''
        finally:
            os.environ.pop('TICKET_TMP_DIR', None)
            if saved is not None:
                os.environ['TICKET_TMP_DIR'] = saved

    def test_override_resolves_identically_and_is_created_0700(self):
        d = self.tmp / 'scratch'
        self.assertEqual(self._bash(d), (0, str(d)))
        self.assertEqual(stat.S_IMODE(os.lstat(d).st_mode), 0o700)
        self.assertEqual(self._py(d), (0, str(d)))
        d2 = self.tmp / 'scratch-py'
        self.assertEqual(self._py(d2), (0, str(d2)))
        self.assertEqual(stat.S_IMODE(os.lstat(d2).st_mode), 0o700)
        self.assertEqual(self._bash(d2), (0, str(d2)))

    def test_uid_default_resolves_identically(self):
        expected = f'/tmp/ticket-auto-{os.geteuid()}'
        rc_b, out_b = self._bash(None)
        rc_p, out_p = self._py(None)
        self.assertEqual(out_b, out_p)
        self.assertEqual(rc_b, rc_p)
        if rc_b == 0:
            self.assertEqual(out_b, expected)

    def test_empty_override_means_default(self):
        self.assertEqual(self._bash(''), self._bash(None))
        self.assertEqual(self._py(''), self._py(None))

    def test_refusals_agree(self):
        loose = self.tmp / 'loose'
        loose.mkdir()
        os.chmod(loose, 0o777)
        target = self.tmp / 'real'
        target.mkdir(mode=0o700)
        link = self.tmp / 'link'
        link.symlink_to(target)
        plain = self.tmp / 'plain-file'
        plain.write_text('x')
        for path in (loose, link, plain):
            with self.subTest(path=path.name):
                self.assertEqual(self._bash(path)[0], 1)
                self.assertEqual(self._py(path)[0], 1)

    def test_file_paths_agree(self):
        d = self.tmp / 'scratch'
        rc, out = self._bash(d, 'CRE-9', 'spawn-meta.txt')
        self.assertEqual(rc, 0)
        os.environ['TICKET_TMP_DIR'] = str(d)
        try:
            self.assertEqual(out, str(phase_dispatch.spawn_meta_path('CRE-9')))
        finally:
            del os.environ['TICKET_TMP_DIR']

    def test_bad_ticket_id_refused_by_both(self):
        d = self.tmp / 'scratch'
        self.assertEqual(self._bash(d, '../x', 'env.sh')[0], 1)
        os.environ['TICKET_TMP_DIR'] = str(d)
        try:
            with self.assertRaises(OSError):
                phase_dispatch.spawn_meta_path('../x')
        finally:
            del os.environ['TICKET_TMP_DIR']

    def test_spawn_meta_is_written_0600(self):
        spawn = build_phase_spawn(
            DispatchTable.load(TABLE_PATH), 'STEP_4_5', 'CRE-9',
            '/w/logs/CRE-9-pipeline.log')
        path = write_spawn_meta('CRE-9', spawn, 's', meta_dir=self.tmp)
        self.assertEqual(stat.S_IMODE(os.lstat(path).st_mode), 0o600)


class TestLoopCaps(unittest.TestCase):
    """Task 4.6 — the four router-managed cycle caps.

    Every value comes from the table. These tests read the caps from the same
    file the code does rather than asserting literals, so raising a cap in the
    JSON does not require editing a test — the thing being asserted is the
    rule, not the number.
    """

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def _loop(self, step_id):
        return self.table.loop(step_id)

    def test_the_table_declares_exactly_three_loops(self):
        # The PR comment reconcile loop is gone: a person's comment after a
        # passed review is a notice, and no step answers it.
        self.assertEqual(len(self.table.loop_steps()), 3)
        self.assertNotIn('STEP_5_5', self.table.step_ids())

    def test_a_non_loop_step_is_reported_as_such(self):
        d = evaluate_loop(self.table, 'STEP_1', {})
        self.assertEqual(d.action, LOOP_NOT_LOOPED)

    def test_under_the_cap_dispatches(self):
        for step_id in self.table.loop_steps():
            loop = self._loop(step_id)
            counters = {loop['counter']: loop['max_iterations'] - 1}
            d = evaluate_loop(self.table, step_id, counters)
            self.assertEqual(d.action, LOOP_DISPATCH, step_id)

    def test_at_the_cap_gate_stops(self):
        for step_id in self.table.loop_steps():
            loop = self._loop(step_id)
            counters = {loop['counter']: loop['max_iterations']}
            d = evaluate_loop(self.table, step_id, counters)
            self.assertEqual(d.action, LOOP_GATE_STOP, step_id)

    def test_exhaustion_uses_the_table_s_named_code(self):
        """Never an invented one: these names are the log contract."""
        for step_id in self.table.loop_steps():
            loop = self._loop(step_id)
            d = evaluate_loop(self.table, step_id,
                              {loop['counter']: loop['max_iterations']})
            self.assertEqual(d.gate_stop_code, loop['gate_stop_code'], step_id)
            self.assertTrue(d.gate_stop_code,
                            f'{step_id} exhausts without a named code')

    def test_every_loop_names_a_gate_stop_code(self):
        """STEP_4_6 shipped with `null` here; task 4.6 named it."""
        for step_id in self.table.loop_steps():
            self.assertTrue(self._loop(step_id).get('gate_stop_code'),
                            f'{step_id} has no gate_stop_code')

    def test_the_pr_review_cap_is_the_code_the_router_also_writes(self):
        d = evaluate_loop(self.table, 'STEP_4_6', {'ITERATION': 3})
        self.assertEqual(d.gate_stop_code, 'PR_REVIEW_EXHAUSTED')

    def test_a_cap_asked_about_at_the_wrong_moment_does_not_apply(self):
        """A post-dispatch cap must not refuse the attempt it is counting.

        Verify's cap is checked after the phase runs. Applying it before would
        cost a ticket its final allowed attempt.
        """
        d = evaluate_loop(self.table, 'STEP_4_5', {'VERIFY_ATTEMPTS': 99},
                          when='pre_dispatch')
        self.assertEqual(d.action, LOOP_DISPATCH)
        self.assertIn('post_dispatch', d.detail)

    def test_a_cap_asked_about_at_its_own_moment_applies(self):
        d = evaluate_loop(self.table, 'STEP_4_5', {'VERIFY_ATTEMPTS': 99},
                          when='post_dispatch')
        self.assertEqual(d.action, LOOP_GATE_STOP)

    def test_a_missing_counter_reads_as_zero_not_as_exhausted(self):
        """A fresh ticket has written no counter yet."""
        d = evaluate_loop(self.table, 'STEP_4_5', {})
        self.assertEqual(d.action, LOOP_DISPATCH)
        self.assertEqual(d.value, 0)

    def test_an_unparseable_counter_reads_as_zero(self):
        d = evaluate_loop(self.table, 'STEP_4_5', {'VERIFY_ATTEMPTS': 'x'})
        self.assertEqual(d.action, LOOP_DISPATCH)

    def test_caps_are_not_duplicated_as_python_constants(self):
        """The limit reported is the table's, whatever the table says."""
        import fleetd.phase_dispatch as mod
        src = Path(mod.__file__).read_text()
        for step_id in self.table.loop_steps():
            loop = self._loop(step_id)
            self.assertNotIn(f"max_iterations = {loop['max_iterations']}", src)
            self.assertNotIn(f"'{loop['gate_stop_code']}'", src,
                             f"{loop['gate_stop_code']} is defined in Python as "
                             f"well as in the table — two authorities on one "
                             f"log-contract string")



class TestDetectResumeBlockParsing(unittest.TestCase):
    """Pure parse of the `DETECT_RESUME_RESULT` block (task 4.3, D7)."""

    def test_parses_the_shipped_grammar(self):
        text = (
            'some stderr noise before the block\n'
            'DETECT_RESUME_RESULT\n'
            '  RESUME_STEP:        STEP_2\n'
            '  COMPLEXITY:         simple\n'
            '  AUTONOMY:           auto\n'
            'END_DETECT_RESUME_RESULT\n'
            'trailing noise after\n'
        )
        fields = parse_detect_resume_block(text)
        self.assertEqual(fields['RESUME_STEP'], 'STEP_2')
        self.assertEqual(fields['COMPLEXITY'], 'simple')
        self.assertEqual(fields['AUTONOMY'], 'auto')
        self.assertNotIn('trailing noise after', fields)

    def test_no_block_yields_empty_fields(self):
        self.assertEqual(parse_detect_resume_block('nothing here'), {})

    def test_empty_value_is_kept_as_empty_string(self):
        text = 'DETECT_RESUME_RESULT\n  BRANCH:             \nEND_DETECT_RESUME_RESULT\n'
        self.assertEqual(parse_detect_resume_block(text)['BRANCH'], '')


_REVIEW_HEAD = [
    '2026-01-01T00:00:00Z|META|schema|info|1',
    '2026-01-01T00:00:01Z|IMPLEMENT|implement|done|Smooth',
    '2026-01-01T00:00:02Z|VERIFY|verify|done|PASS',
]
_BLOCK = '2026-01-01T00:01:00Z|PR-REVIEW|pr-review|done|BLOCK — a finding'
_STOPPED = '2026-01-01T00:01:01Z|META|outcome|info|stopped: gate-stop '
# name, lines after the head, reviews in a row that ended BLOCK (None: the
# rule does not apply), detect-resume.sh's RESUME_STEP with no `gh` answer.
REVIEW_BLOCK_CASES = [
    ('no review yet', [], None, 'STEP_4_6'),
    ('one', [_BLOCK, _STOPPED], 1, 'STEP_4_6'),
    ('two', [_BLOCK, _STOPPED] * 2, 2, 'STEP_4_6'),
    ('three', [_BLOCK, _STOPPED] * 3, 3, 'PR_REVIEW_EXHAUSTED'),
    ('four', [_BLOCK, _STOPPED] * 4, 4, 'PR_REVIEW_EXHAUSTED'),
    ('a warn between',
     [_BLOCK] * 3 + ['2026-01-01T00:02:00Z|PR-REVIEW|pr-review|done|WARN — x',
                     _BLOCK], 1, 'STEP_4_6'),
    ('passed after', [_BLOCK] * 3 + [
        '2026-01-01T00:02:00Z|PR-REVIEW|pr-review|done|OK — fine'],
     None, 'STEP_5'),
    ('a merge record after', [_BLOCK] * 3 + [
        '2026-01-01T00:02:00Z|META|pr-merged|info|by a person'],
     None, 'STEP_5'),
    ('a manual merge after', [_BLOCK, _STOPPED,
                              '2026-01-01T00:02:00Z|META|manual-merge|info|#4'],
     None, 'STEP_5'),
    ('a merge decision after', [
        _BLOCK, '2026-01-01T00:02:00Z|PR-REVIEW|merge-decision|done|merged'],
     None, 'STEP_5'),
    ('left out of the merge is no merge', [
        _BLOCK, '2026-01-01T00:02:00Z|META|manual-merge|info|not-needed #4'],
     1, 'STEP_4_6'),
    ('text in a message is no record', [
        _BLOCK, '2026-01-01T00:02:00Z|META|note|info|x|META|pr-merged|info|y'],
     1, 'STEP_4_6'),
]


class TestReviewBlocksAtResume(unittest.TestCase):
    """A PR review that ended BLOCK is reviewed again at resume, up to the
    review limit; `detect-resume.sh` and fleetd hold the same rule."""

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)
        self.loop = self.table.loop('STEP_4_6')

    def test_the_count(self):
        for name, tail, want, _step in REVIEW_BLOCK_CASES:
            with self.subTest(name):
                self.assertEqual(
                    phase_dispatch.review_blocks(_REVIEW_HEAD + tail), want)

    def test_the_count_starts_at_a_persons_start(self):
        lines = _REVIEW_HEAD + [_BLOCK, _STOPPED] * 3
        self.assertEqual(phase_dispatch.review_blocks(lines, len(lines)), 0)
        self.assertEqual(
            phase_dispatch.review_blocks(lines + [_BLOCK], len(lines)), 1)
        # Not BLOCK at the end: the rule does not apply, wherever the start.
        self.assertIsNone(phase_dispatch.review_blocks(
            lines + ['2026-01-01T00:02:00Z|PR-REVIEW|pr-review|done|OK'],
            len(lines)))

    def test_the_limit_is_the_loops_and_the_stop_names_its_code(self):
        limit = self.loop['max_iterations']
        self.assertIsNone(phase_dispatch.route_review_resume(self.table, None))
        self.assertIsNone(
            phase_dispatch.route_review_resume(self.table, limit - 1))
        stop = phase_dispatch.route_review_resume(self.table, limit)
        self.assertEqual(stop.kind, NEXT_TERMINAL)
        self.assertEqual(stop.exit_code, 1)
        self.assertEqual(stop.gate_stop_code, self.loop['gate_stop_code'])
        self.assertFalse(stop.already_logged)

    def test_the_scripts_stop_is_the_review_step(self):
        code = self.loop['gate_stop_code']
        self.assertEqual(
            phase_dispatch.adopted_step(self.table, code), 'STEP_4_6')
        for step in ('STEP_4_6', 'STEP_5', 'done', 'GATE_HELD', ''):
            self.assertEqual(
                phase_dispatch.adopted_step(self.table, step), step)

    def test_the_script_gives_the_same_answer(self):
        """`detect-resume.sh` over the same logs, with a `gh` that is not
        signed in (the pull request's state is not read)."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'bin').mkdir()
            (root / 'home').mkdir()
            stub = root / 'bin' / 'gh'
            stub.write_text('#!/usr/bin/env bash\nexit 1\n')
            stub.chmod(0o755)
            env = {k: v for k, v in os.environ.items()
                   if not k.startswith('FLEET_')}
            env.update({
                'CLAUDE_SKILLS_LIB': str(TICKET_AUTO_LIB),
                'PATH': f"{root / 'bin'}:{env.get('PATH', os.defpath)}",
                'HOME': str(root / 'home'),
            })
            limit = self.loop['max_iterations']
            for i, (name, tail, want, step) in enumerate(REVIEW_BLOCK_CASES):
                with self.subTest(name):
                    tid = f'CRE-{4400 + i}'
                    work = root / str(i)
                    (work / 'logs').mkdir(parents=True)
                    (work / 'logs' / f'{tid}-pipeline.log').write_text(
                        '\n'.join(_REVIEW_HEAD + tail) + '\n')
                    done = subprocess.run(
                        ['bash', str(DETECT_RESUME_SCRIPT), tid],
                        capture_output=True, text=True, timeout=120,
                        cwd=str(work), env=env)
                    self.assertEqual(done.returncode, 0, done.stderr)
                    got = parse_detect_resume_block(done.stdout)['RESUME_STEP']
                    self.assertEqual(got, step)
                    # fleetd's own answer for the same log.
                    stop = phase_dispatch.route_review_resume(
                        self.table, want)
                    if want is None:
                        continue
                    self.assertEqual(
                        phase_dispatch.adopted_step(self.table, got),
                        'STEP_4_6')
                    self.assertEqual(stop is not None, want >= limit)
                    self.assertEqual(
                        got == self.loop['gate_stop_code'], stop is not None)


class TestAdoptPositionAgainstTheRealScript(unittest.TestCase):
    """`detect-resume.sh` is invoked at most once per ticket (D7) — these run
    the shipped script for real rather than a hand-written fixture, so a
    change to its `RESUME_STEP` vocabulary is caught here, not in production.
    """

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.project_dir = Path(self._tmp.name)
        (self.project_dir / 'logs').mkdir()
        # detect-resume.sh reads the per-ticket dir lib/log-dir.sh resolves
        # (state-root-anchor): an absolute FLEET_PIPELINE_LOG_DIR wins over
        # $PWD/logs, and _hermetic points it at a scratch dir. Name this
        # fixture's logs dir instead.
        env_patch = mock.patch.dict(
            os.environ,
            {'FLEET_PIPELINE_LOG_DIR': str(self.project_dir / 'logs')})
        env_patch.start()
        self.addCleanup(env_patch.stop)

    def tearDown(self):
        self._tmp.cleanup()

    def _env(self):
        env = dict(os.environ)
        env['CLAUDE_SKILLS_LIB'] = str(TICKET_AUTO_LIB)
        return env

    def test_no_prior_log_adopts_step_1(self):
        step, fields = adopt_position_via_detect_resume(
            'CRE-4301', project_dir=self.project_dir,
            script=DETECT_RESUME_SCRIPT)
        self.assertEqual(step, 'STEP_1')
        self.assertEqual(fields['RESUME_STEP'], 'STEP_1')

    def test_appraise_done_adopts_step_2(self):
        log = self.project_dir / 'logs' / 'CRE-4302-pipeline.log'
        log.write_text(
            '2026-01-01T00:00:00Z|META|schema|info|1\n'
            '2026-01-01T00:00:01Z|APPRAISE|appraise|done|ok\n'
        )
        step, fields = adopt_position_via_detect_resume(
            'CRE-4302', project_dir=self.project_dir,
            script=DETECT_RESUME_SCRIPT)
        self.assertEqual(step, 'STEP_2')

    def test_completed_pipeline_adopts_done(self):
        log = self.project_dir / 'logs' / 'CRE-4303-pipeline.log'
        log.write_text(
            '2026-01-01T00:00:00Z|META|schema|info|1\n'
            '2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6\n'
        )
        step, _fields = adopt_position_via_detect_resume(
            'CRE-4303', project_dir=self.project_dir,
            script=DETECT_RESUME_SCRIPT)
        self.assertEqual(step, 'done')

    def test_schema_mismatch_raises_rather_than_returning_a_bogus_step(self):
        log = self.project_dir / 'logs' / 'CRE-4304-pipeline.log'
        log.write_text('2026-01-01T00:00:00Z|META|schema|info|99\n')
        with self.assertRaises(ResumeAdoptError):
            adopt_position_via_detect_resume(
                'CRE-4304', project_dir=self.project_dir,
                script=DETECT_RESUME_SCRIPT)

    def test_unresolvable_repos_root_raises_rather_than_parking_a_hold(self):
        # GitHub #902: a held ticket whose manifest cannot be read (no
        # REPOS_ROOT anywhere) is not GATE_STILL_HELD; adoption refuses.
        log = self.project_dir / 'logs' / 'CRE-4306-pipeline.log'
        log.write_text(
            '2026-01-01T00:00:00Z|META|schema|info|1\n'
            '2026-01-01T00:00:01Z|APPRAISE|appraise|done|complexity=complex\n'
            '2026-01-01T00:00:02Z|GATE|gate|fail|held: complex ticket\n'
        )
        env = {k: v for k, v in os.environ.items() if k != 'REPOS_ROOT'}
        env['TICKET_TMP_DIR'] = str(self.project_dir / 'scratch')
        with mock.patch.dict(os.environ, env, clear=True):
            with self.assertRaises(ResumeAdoptError) as ctx:
                adopt_position_via_detect_resume(
                    'CRE-4306', project_dir=self.project_dir,
                    script=DETECT_RESUME_SCRIPT)
        self.assertIn('REPOS_ROOT_UNRESOLVED', str(ctx.exception))

    def test_missing_script_is_reported_not_swallowed(self):
        with tempfile.TemporaryDirectory() as empty:
            with self.assertRaises(ResumeAdoptError):
                adopt_position_via_detect_resume(
                    'CRE-4305', project_dir=self.project_dir,
                    script=Path(empty) / 'no-such-script.sh')

    def test_default_script_path_resolves_under_the_repo_checkout(self):
        # No CLAUDE_SKILLS_LIB, no installed skills dir override — falls
        # back to the checkout, matching dispatch_table_path's own fallback.
        self.assertEqual(detect_resume_script_path(lib_dir=TICKET_AUTO_LIB),
                         DETECT_RESUME_SCRIPT)


class _FakePositionStore:
    """The two `FleetStore` methods `resolve_dispatch_position` calls."""

    def __init__(self, position=None):
        self._position = position
        self.recorded = []

    def get_position(self, tid):
        return self._position

    def record_position(self, tid, position, source='dispatch'):
        self.recorded.append((tid, position, source))
        self._position = {'position': position, 'source': source}


class TestResolveDispatchPosition(unittest.TestCase):
    """design.md D7 — a store-recorded position wins; adoption runs once."""

    def test_recorded_position_is_returned_without_adopting(self):
        store = _FakePositionStore(
            position={'position': 'STEP_4', 'source': 'dispatch'})
        step, source, fields = resolve_dispatch_position(
            store, 'CRE-1', script=Path('/does/not/exist.sh'))
        self.assertEqual((step, source, fields), ('STEP_4', 'dispatch', {}))
        self.assertEqual(store.recorded, [])  # no second write

    def test_no_recorded_position_adopts_and_records_it(self):
        store = _FakePositionStore(position=None)
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / 'logs').mkdir()
            step, source, fields = resolve_dispatch_position(
                store, 'CRE-2', project_dir=tmp,
                script=DETECT_RESUME_SCRIPT)
        self.assertEqual(step, 'STEP_1')
        self.assertEqual(source, 'adopted')
        self.assertEqual(fields.get('RESUME_STEP'), 'STEP_1')
        self.assertEqual(store.recorded, [('CRE-2', 'STEP_1', 'adopted')])

    def test_a_gate_hold_resume_step_is_not_a_dispatch_table_step_id(self):
        # Confirms the vocabulary a caller must branch on before treating an
        # adopted position as spawnable — gate_hold.py (D14) owns these.
        self.assertEqual(GATE_HOLD_RESUME_STEPS,
                         frozenset({'GATE_HELD', 'GATE_STILL_HELD'}))


if __name__ == '__main__':
    unittest.main()


class TestVerifyCheckpointResume(unittest.TestCase):
    """task 4.7's fourth channel — mid-run VERIFY crash resume."""

    def test_resumes_at_the_last_checkpoint_step_name(self):
        lines = [
            '2026-01-01T00:00:01Z|VERIFY|build-plan|done|ok',
            '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
            '2026-01-01T00:00:03Z|VERIFY|checkpoint|done|criterion-2-pass',
        ]
        # DET-RV-16: `checkpoint` is not a ticket-verify --from-step value.
        # It resumes as execute-steps, which the browser correction maps to
        # build-plan; the criterion number travels separately.
        self.assertEqual(last_verify_checkpoint(lines), 'build-plan')
        self.assertEqual(last_verify_criterion(lines), '2')

    def test_checkpoints_are_scoped_to_the_current_attempt(self):
        # Attempt 1 passed criterion 1 and then FAILed. Attempt 2 runs
        # against re-implemented code and must not inherit attempt 1's
        # checkpoint or sub-steps.
        lines = [
            '2026-01-01T00:00:01Z|VERIFY|build-plan|done|ok',
            '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
            '2026-01-01T00:00:03Z|VERIFY|report|done|ok',
            '2026-01-01T00:00:04Z|VERIFY|verify|fail|FAIL',
            '2026-01-01T00:00:05Z|IMPLEMENT|implement|done|re',
        ]
        self.assertEqual(last_verify_checkpoint(lines), '')
        self.assertEqual(last_verify_criterion(lines), '')
        lines.append(
            '2026-01-01T00:00:06Z|VERIFY|checkpoint|done|criterion-1-pass')
        self.assertEqual(last_verify_criterion(lines), '1')

    def test_a_gap_ends_the_run_of_passed_criteria(self):
        # The worker skips 1..N, so a criterion with no pass line must not
        # be inside it.
        def crit(*numbers):
            return last_verify_criterion([
                f'T|VERIFY|checkpoint|done|criterion-{n}-pass'
                for n in numbers])
        self.assertEqual(crit(2), '')
        self.assertEqual(crit(1, 2, 4), '2')
        self.assertEqual(crit(2, 1, 1, 3), '3')

    def test_recorded_zombie_close_keeps_the_crashed_attempts_checkpoint(self):
        # #607: a recorded synthetic close is a crash, not a verdict — the
        # code was never re-implemented, so passed criteria stay passed.
        lines = [
            '2026-01-01T00:00:01Z|VERIFY|verify|waiting|Agent launched',
            '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
            '2026-01-01T00:00:03Z|VERIFY|verify|fail|zombie-detected: VERIFY verify',
        ]
        self.assertEqual(last_verify_criterion(lines, ['synthetic|3']), '1')
        self.assertEqual(last_verify_checkpoint(lines, ['synthetic|3']),
                         'build-plan')
        # Trust boundary: the same line unrecorded is a verdict.
        self.assertEqual(last_verify_criterion(lines), '')
        # A re-implement still ends the attempt.
        lines.append('2026-01-01T00:00:04Z|IMPLEMENT|implement|done|re')
        self.assertEqual(last_verify_criterion(lines, ['synthetic|3']), '')

    def test_operator_interventions_end_the_checkpoint_scope(self):
        # A recorded operator-stopped close and an honoured reset are
        # interventions, not crashes: earlier passes are not trusted.
        stopped = [
            '2026-01-01T00:00:01Z|VERIFY|verify|waiting|Agent launched',
            '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
            '2026-01-01T00:00:03Z|VERIFY|verify|fail|operator-stopped: VERIFY verify',
        ]
        self.assertEqual(last_verify_criterion(stopped, ['synthetic|3']), '')
        crashed = [
            '2026-01-01T00:00:01Z|VERIFY|verify|waiting|Agent launched',
            '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
            '2026-01-01T00:00:03Z|META|verify-attempts-reset|info|fixed',
            '2026-01-01T00:00:04Z|VERIFY|verify|fail|zombie-detected: VERIFY verify',
        ]
        self.assertEqual(last_verify_criterion(crashed, ['synthetic|4']), '1')
        self.assertEqual(
            last_verify_criterion(crashed, ['synthetic|4', 'reset|3|t|fixed']),
            '')
        # A reset recorded at the last line of the log also counts.
        self.assertEqual(
            last_verify_criterion(crashed[:2], ['reset|2|t|fixed']), '')

    def test_browser_state_cannot_be_resumed_so_falls_back_to_build_plan(self):
        for substep in ('browser-session', 'navigate', 'execute-steps'):
            lines = [f'2026-01-01T00:00:01Z|VERIFY|{substep}|done|ok']
            self.assertEqual(last_verify_checkpoint(lines), 'build-plan',
                             f'substep={substep}')

    def test_unknown_or_setup_step_restarts_from_step_1(self):
        # #620: only values ticket-verify's --from-step table knows pass
        # through; setup steps and any unknown step restart the phase.
        for substep in ('load-context', 'seed-apply', 'seed-precheck',
                        'verify-lock',
                        'worktree-setup', 'pre-flight', 'report',
                        'some-future-step'):
            lines = [
                '2026-01-01T00:00:01Z|VERIFY|load-context|done|ok',
                f'2026-01-01T00:00:02Z|VERIFY|{substep}|done|ok',
            ]
            self.assertEqual(last_verify_checkpoint(lines), '',
                             f'substep={substep}')

    def test_only_build_plan_passes_through(self):
        # build-plan is written after Step 1.6; load-context before it, so
        # resuming at load-context would skip the lock, env and seeds.
        lines = ['2026-01-01T00:00:01Z|VERIFY|build-plan|done|ok']
        self.assertEqual(last_verify_checkpoint(lines), 'build-plan')
        lines = ['2026-01-01T00:00:01Z|VERIFY|load-context|done|ok']
        self.assertEqual(last_verify_checkpoint(lines), '')

    def test_no_completed_substep_returns_empty(self):
        self.assertEqual(last_verify_checkpoint([]), '')
        self.assertEqual(
            last_verify_checkpoint(['2026-01-01T00:00:01Z|VERIFY|verify|waiting|']),
            '')

    def test_the_verify_terminal_and_inspector_lines_are_excluded(self):
        lines = [
            '2026-01-01T00:00:01Z|VERIFY|checkpoint|done|criterion-1-pass',
            '2026-01-01T00:00:02Z|VERIFY|phase-inspector-verify|done|ok',
            '2026-01-01T00:00:03Z|VERIFY|verify|done|PASS',
        ]
        # The verify terminal ends the attempt, so nothing before it resumes.
        self.assertEqual(last_verify_checkpoint(lines), '')
        lines = lines[:2]
        self.assertEqual(last_verify_checkpoint(lines), 'build-plan')

    def test_a_different_phases_done_line_is_ignored(self):
        lines = ['2026-01-01T00:00:01Z|IMPLEMENT|implement|done|ok']
        self.assertEqual(last_verify_checkpoint(lines), '')


class TestVerifyCheckpointParity(unittest.TestCase):
    """The Python reconstruction must match the real script's VERIFY_FROM —
    not a hand-picked "sensible" answer, the one production actually uses,
    since a divergence here would resume a retried worker from the wrong
    sub-step silently.
    """

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.project_dir = Path(self._tmp.name)
        (self.project_dir / 'logs').mkdir()
        # detect-resume.sh reads the per-ticket dir lib/log-dir.sh resolves
        # (state-root-anchor): an absolute FLEET_PIPELINE_LOG_DIR wins over
        # $PWD/logs, and _hermetic points it at a scratch dir. Name this
        # fixture's logs dir instead.
        env_patch = mock.patch.dict(
            os.environ,
            {'FLEET_PIPELINE_LOG_DIR': str(self.project_dir / 'logs')})
        env_patch.start()
        self.addCleanup(env_patch.stop)

    def tearDown(self):
        self._tmp.cleanup()

    def _real_verify_from(self, tid, log_lines, ctl=None):
        log = self.project_dir / 'logs' / f'{tid}-pipeline.log'
        log.write_text(
            '2026-01-01T00:00:00Z|META|schema|info|1\n'
            + '\n'.join(log_lines) + ('\n' if log_lines else '')
        )
        if ctl:
            Path(f'{log}.verify-ctl').write_text('\n'.join(ctl) + '\n')
        env = dict(os.environ)
        env['CLAUDE_SKILLS_LIB'] = str(TICKET_AUTO_LIB)
        proc = subprocess.run(
            ['bash', str(DETECT_RESUME_SCRIPT), tid],
            capture_output=True, text=True, timeout=60,
            cwd=str(self.project_dir), env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        fields = parse_detect_resume_block(proc.stdout)
        # The script may append to the log (a zombie close) and record that
        # line in the control file; the Python side reads both as they are
        # after the run, exactly like fleetd would on its next dispatch.
        self.after_lines = log.read_text().splitlines()
        self.after_ctl = phase_dispatch.read_verify_ctl(str(log))
        return fields.get('VERIFY_FROM', ''), fields.get('VERIFY_CHECKPOINT', '')

    def test_parity_across_fixtures(self):
        fixtures = [
            ('CRE-P1', [
                '2026-01-01T00:00:01Z|VERIFY|build-plan|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:03Z|VERIFY|checkpoint|done|criterion-2-pass',
            ]),
            ('CRE-P2', [
                '2026-01-01T00:00:01Z|VERIFY|build-plan|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:03Z|VERIFY|navigate|done|ok',
            ]),
            ('CRE-P3', []),
            ('CRE-P3G', [
                '2026-01-01T00:00:01Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-2-pass',
                '2026-01-01T00:00:03Z|VERIFY|checkpoint|done|criterion-4-pass',
            ]),
            ('CRE-P3H', [
                '2026-01-01T00:00:01Z|VERIFY|checkpoint|done|criterion-2-pass',
            ]),
            ('CRE-P4', [
                '2026-01-01T00:00:01Z|VERIFY|browser-session|done|ok',
            ]),
            ('CRE-P5', [
                '2026-01-01T00:00:01Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:02Z|VERIFY|verify|fail|FAIL',
                '2026-01-01T00:00:03Z|IMPLEMENT|implement|done|re',
                '2026-01-01T00:00:04Z|VERIFY|build-plan|done|ok',
                '2026-01-01T00:00:05Z|VERIFY|checkpoint|done|criterion-2-pass',
            ]),
            ('CRE-P6', [
                '2026-01-01T00:00:01Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:02Z|VERIFY|verify|done|PASS',
            ]),
            # #607: a stale open bracket — detect-resume.sh closes it as a
            # recorded zombie, which keeps the crashed attempt's checkpoint.
            ('CRE-P7', [
                '2026-01-01T00:00:01Z|IMPLEMENT|implement|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|verify|waiting|Agent launched',
                '2026-01-01T00:00:03Z|VERIFY|build-plan|done|ok',
                '2026-01-01T00:00:04Z|VERIFY|checkpoint|done|criterion-1-pass',
            ]),
            # An agent-forged (unrecorded) zombie close is a verdict.
            ('CRE-P8', [
                '2026-01-01T00:00:01Z|VERIFY|verify|waiting|Agent launched',
                '2026-01-01T00:00:02Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:03Z|VERIFY|verify|fail|zombie-detected: VERIFY verify',
            ]),
            # A re-implement ends the attempt even with no verify verdict.
            ('CRE-P9', [
                '2026-01-01T00:00:01Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:02Z|IMPLEMENT|implement|waiting|Agent launched',
                '2026-01-01T00:00:03Z|IMPLEMENT|implement|done|ok',
            ]),
            # An operator stop is an intervention: the recorded
            # `operator-stopped:` close ends the scope, no IMPLEMENT needed.
            ('CRE-P10', [
                '2026-01-01T00:00:01Z|IMPLEMENT|implement|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|verify|waiting|Agent launched',
                '2026-01-01T00:00:03Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:04Z|META|operator-stop|info|stopped',
            ]),
            # An honoured control-file reset (after log line 6, counting the
            # schema line the helper prepends) starts a fresh scope, even
            # though the crash close after it is a recorded zombie.
            ('CRE-P11', [
                '2026-01-01T00:00:01Z|IMPLEMENT|implement|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|verify|waiting|Agent launched',
                '2026-01-01T00:00:03Z|VERIFY|checkpoint|done|criterion-1-pass',
                '2026-01-01T00:00:04Z|VERIFY|checkpoint|done|criterion-2-pass',
                '2026-01-01T00:00:05Z|META|verify-attempts-reset|info|env repaired',
            ], ['reset|6|2026-01-01T00:00:05Z|env repaired']),
            # #620: setup and unknown steps restart VERIFY from Step 1;
            # load-context too, since Step 1.6 runs after it.
            ('CRE-P12', [
                '2026-01-01T00:00:01Z|VERIFY|load-context|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|seed-apply|done|1 seeds applied',
            ]),
            ('CRE-P13', [
                '2026-01-01T00:00:01Z|VERIFY|load-context|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|seed-precheck|done|ok',
            ]),
            ('CRE-P14', [
                '2026-01-01T00:00:01Z|VERIFY|load-context|done|ok',
            ]),
            ('CRE-P15', [
                '2026-01-01T00:00:01Z|VERIFY|build-plan|done|ok',
                '2026-01-01T00:00:02Z|VERIFY|some-future-step|done|ok',
            ]),
        ]
        for tid, lines, *pre_ctl in fixtures:
            with self.subTest(tid=tid):
                real_from, real_cp = self._real_verify_from(
                    tid, lines, pre_ctl[0] if pre_ctl else None)
                after, ctl = self.after_lines, self.after_ctl
                self.assertEqual(last_verify_checkpoint(after, ctl), real_from,
                                 f'{tid}: {after}')
                self.assertEqual(last_verify_criterion(after, ctl), real_cp,
                                 f'{tid}: {after}')
                self.assertNotEqual(real_from, 'checkpoint')
        # The zombie fixture really exercised the recorded-close path.
        real_from, real_cp = self._real_verify_from(
            'CRE-P7', dict(f[:2] for f in fixtures)['CRE-P7'])
        self.assertEqual(real_cp, '1')
        self.assertTrue(any(c.startswith('synthetic|') for c in self.after_ctl))
        # The intervention fixtures really had something to drop.
        by_tid = {f[0]: f for f in fixtures}
        for name in ('CRE-P10', 'CRE-P11'):
            tid, lines, *pre_ctl = by_tid[name]
            _, real_cp = self._real_verify_from(
                tid, lines, pre_ctl[0] if pre_ctl else None)
            self.assertEqual(real_cp, '', tid)
            self.assertTrue(
                any(c.startswith('synthetic|') for c in self.after_ctl), tid)


class TestDriftPreventionCoverage(unittest.TestCase):
    """Group 5 — the table is canonical (design.md D3); a Python map that
    silently falls out of step with it is exactly the failure the canonical
    file exists to prevent.

    Coverage here is narrower than "every step_id has code": `DispatchTable`
    loads the JSON directly rather than transcribing it (task 4.2), and
    `evaluate_loop` reads `max_iterations`/`gate_stop_code` straight off the
    table rather than a Python copy (task 4.6, asserted from the other
    direction by `TestLoopCaps.test_caps_are_not_duplicated_as_python_constants`)
    — for those, nothing can drift because there is only one copy.

    A loop-bearing step and a verdict-bearing phase are *not* the same thing
    — this was the first thing the coverage test actually caught while being
    written: STEP_3_5 (GATE-reconcile) declares a `loop` in the table, but
    `LOOP_BEARING_PHASES` deliberately excludes GATE (design.md D12 — it is
    classified on deterministic evidence, the same checks `gate-check.sh`
    performs, not on a PASS/FAIL/OK/WARN vocabulary it never emits), so
    `table.loop_steps()` is not a usable reference set for verdict coverage.
    The real, table-independent risk is `LOOP_BEARING_PHASES` and
    `_FAILING_VERDICTS` (task 4.9's rung-2 pair) drifting from *each other* —
    both gate the same "does this phase have a verdict, and what counts as a
    failure" decision in `classify_phase`, and a phase added to one without
    the other degrades silently rather than raising: added to
    `LOOP_BEARING_PHASES` alone, `_FAILING_VERDICTS.get(phase, frozenset())`
    returns an empty failing set and every claimed verdict reads as `done`.

    Task 5.2's other half — that `max_iterations`/`gate_stop_code` values
    actually used at cap match the table's — is already asserted for all
    four loop-bearing steps by `TestLoopCaps.test_at_the_cap_gate_stops` and
    `.test_exhaustion_uses_the_table_s_named_code`; cited per task 5.4 rather
    than re-asserted here.

    Task 5.3's regression guard was verified by hand, not committed as a
    meta-test (no other test in this suite tests a test): temporarily
    dropping 'VERIFY' from `LOOP_BEARING_PHASES` failed
    `test_loop_bearing_phases_and_failing_verdicts_name_the_same_phases`
    with exactly the asymmetry it describes, confirming the guard watches
    the thing it claims to; restored immediately after.

    Task 5.4's scope acknowledgement: this guards ~19 lines of dispatch
    sequencing, not the ~650 lines of per-step orchestration logic at
    `SKILL.md:664-1310` that actually encode pipeline behaviour. Tasks
    4.10-4.12 (preamble, between-phase orchestration, spawn bracket) are what
    keep *that* from drifting — via table generation and the `orchestration.py`
    executor holding no step list of its own (D20) — not this test.
    """

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def test_every_real_step_id_resolves_without_raising(self):
        # The entry point every other assertion here builds on: a step_id
        # the table declares must be dispatchable, not just enumerable.
        for step_id in self.table.step_ids():
            with self.subTest(step_id=step_id):
                self.table.get(step_id)  # raises DispatchTableError on drift

    def test_every_step_with_a_spawn_block_builds_a_phase_spawn(self):
        # A step declaring `spawn.skill` must actually build — a gap here is
        # a step the table thinks dispatches an agent and the module cannot
        # turn into one.
        for step_id in self.table.step_ids():
            step = self.table.get(step_id)
            if not (step.get('spawn') or {}).get('skill'):
                continue
            with self.subTest(step_id=step_id):
                spawn = build_phase_spawn(
                    self.table, step_id, 'CRE-COVERAGE',
                    '/w/logs/CRE-COVERAGE-pipeline.log')
                self.assertTrue(spawn.skill)
                self.assertTrue(spawn.prompt)

    def test_loop_bearing_phases_and_failing_verdicts_name_the_same_phases(self):
        # The pair task 4.9's rung 2 actually reads together — see the class
        # docstring for why `table.loop_steps()` is not the reference set.
        self.assertEqual(LOOP_BEARING_PHASES,
                         frozenset(phase_dispatch._FAILING_VERDICTS))

    def test_gate_reconcile_is_loop_bearing_but_not_verdict_bearing(self):
        # Documents the exact asymmetry the class docstring explains, so a
        # future reader does not "fix" LOOP_BEARING_PHASES by adding GATE.
        self.assertIn('STEP_3_5', self.table.loop_steps())
        self.assertEqual(self.table.phase_of('STEP_3_5'), 'GATE')
        self.assertNotIn('GATE', LOOP_BEARING_PHASES)


class TestPhaseContract(unittest.TestCase):
    """agent-observer Inc 3 (design.md D4/D7): build_phase_contract.

    Uses an injected `ticket_auto_root`/env file rather than ambient machine
    state — a real, observed staleness (the installed plugin cache missing a
    newly-added agent .md) surfaced during this change's own development and
    must not make these tests flaky depending on what happens to be
    installed on the machine running them.
    """

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        (self.root / 'agents').mkdir(parents=True)
        self.repos_root = self.root / 'repos'
        self.repos_root.mkdir()
        self.env_file = self.root / 'env.sh'

    def tearDown(self):
        self._tmp.cleanup()

    def _write_agent_md(self, name, tools):
        (self.root / 'agents' / f'{name}.md').write_text(
            f'---\nname: {name}\ntools: {tools}\n---\nbody\n')

    def _write_env(self, **kv):
        lines = [f'export {k}="{v}"' for k, v in kv.items()]
        self.env_file.write_text('\n'.join(lines) + '\n')

    def _ticket_dir(self, tid, slug='fix-thing'):
        d = self.repos_root / f'{tid}--{slug}'
        d.mkdir(parents=True, exist_ok=True)
        return d

    def _contract(self, step_id, tid='CRE-9', env_file=None):
        return phase_dispatch.build_phase_contract(
            self.table, step_id, tid,
            env_file=str(env_file) if env_file else None,
            ticket_auto_root=self.root)

    def test_objective_and_expected_behaviour_come_from_the_table(self):
        c = self._contract('STEP_1')
        self.assertEqual(c['objective'],
                         'Investigate the ticket and produce complexity score')
        self.assertEqual(c['expected_behaviour'], 'Follow the skill exactly.')

    def test_allowed_tools_read_from_agent_frontmatter(self):
        self._write_agent_md('ticket-appraise-agent', 'Bash, Read, Grep')
        c = self._contract('STEP_1')
        self.assertEqual(c['allowed_tools'], ['Bash', 'Read', 'Grep'])

    def test_allowed_tools_is_none_when_agent_md_is_missing(self):
        c = self._contract('STEP_1')  # no agent .md written
        self.assertIsNone(c['allowed_tools'])

    def test_success_and_failure_criteria_for_a_loop_bearing_phase(self):
        # Per _VERDICT_TOKENS minus _FAILING_VERDICTS['VERIFY'] — the
        # universal phase-result-schema.md VERDICT enum is not phase-
        # restricted (classify_phase itself checks `verdict in failing`
        # against the full enum, not a phase-specific subset), so this
        # matches classify_phase's actual behavior rather than VERIFY's
        # own "normally only PASS/FAIL" convention.
        # #1006: a VERIFY BLOCK is no pass, and neither is a WARN
        # (phase-route.sh agrees).
        c = self._contract('STEP_4_5')  # VERIFY
        self.assertEqual(c['success_criteria']['claimed_verdict_in'],
                         ['PASS'])
        self.assertEqual(c['failure_conditions']['claimed_verdict_in'],
                         ['BLOCK', 'FAIL', 'WARN'])
        self.assertEqual(c['failure_conditions']['gate_stop_code'], 'VERIFY_EXHAUSTED')

    def test_non_loop_bearing_phase_has_no_verdict_vocabulary(self):
        c = self._contract('STEP_1')  # APPRAISE
        self.assertEqual(c['success_criteria'], {})
        self.assertEqual(c['failure_conditions']['claimed_verdict_in'], [])
        self.assertIsNone(c['failure_conditions']['gate_stop_code'])

    def test_allowed_paths_resolves_ticket_dir_for_appraise(self):
        self._ticket_dir('CRE-9')
        self._write_env(REPOS_ROOT=str(self.repos_root))
        c = self._contract('STEP_1', env_file=self.env_file)
        self.assertEqual(c['allowed_paths'], [str(self.repos_root / 'CRE-9--fix-thing')])
        self.assertIsNone(c['allowed_paths_disabled_reason'])

    def test_allowed_paths_disabled_when_ticket_dir_does_not_exist(self):
        self._write_env(REPOS_ROOT=str(self.repos_root))
        c = self._contract('STEP_1', env_file=self.env_file)
        self.assertIsNone(c['allowed_paths'])
        self.assertIn('unresolved', c['allowed_paths_disabled_reason'])

    def test_allowed_paths_disabled_when_repos_root_unavailable(self):
        c = self._contract('STEP_1')  # no env file at all
        self.assertIsNone(c['allowed_paths'])
        self.assertIn('REPOS_ROOT', c['allowed_paths_disabled_reason'])

    def test_allowed_paths_finds_ticket_dir_under_the_tickets_root(self):
        # Two folders (Dexter): the worker made the workspace in the
        # tickets root, and REPOS_ROOT holds only the repositories.
        tickets = self.root / 'project'
        (tickets / 'CRE-9--fix-thing').mkdir(parents=True)
        self._write_env(REPOS_ROOT=str(self.repos_root))
        c = phase_dispatch.build_phase_contract(
            self.table, 'STEP_1', 'CRE-9', env_file=str(self.env_file),
            ticket_auto_root=self.root, tickets_root=str(tickets))
        self.assertEqual(c['allowed_paths'],
                         [str(tickets / 'CRE-9--fix-thing')])
        self.assertIsNone(c['allowed_paths_disabled_reason'])

    def test_allowed_paths_unresolved_names_both_folders(self):
        tickets = self.root / 'project'
        tickets.mkdir()
        self._write_env(REPOS_ROOT=str(self.repos_root))
        c = phase_dispatch.build_phase_contract(
            self.table, 'STEP_1', 'CRE-9', env_file=str(self.env_file),
            ticket_auto_root=self.root, tickets_root=str(tickets))
        self.assertIsNone(c['allowed_paths'])
        self.assertIn(str(tickets), c['allowed_paths_disabled_reason'])
        self.assertIn(str(self.repos_root),
                      c['allowed_paths_disabled_reason'])

    def test_allowed_paths_disabled_when_ticket_dir_is_ambiguous(self):
        self._ticket_dir('CRE-9', slug='fix-thing')
        self._ticket_dir('CRE-9', slug='alt-slug')
        self._write_env(REPOS_ROOT=str(self.repos_root))
        c = self._contract('STEP_1', env_file=self.env_file)
        self.assertIsNone(c['allowed_paths'])

    def test_implement_resolves_ticket_dir_and_worktree_when_both_exist(self):
        self._ticket_dir('CRE-9')
        self._write_env(REPOS_ROOT=str(self.repos_root))
        wt = self.repos_root / '.ticket-auto' / 'worktrees' / 'CRE-9' / 'my-repo'
        wt.mkdir(parents=True)
        c = self._contract('STEP_4', env_file=self.env_file)
        self.assertEqual(set(c['allowed_paths']),
                         {str(self.repos_root / 'CRE-9--fix-thing'), str(wt)})

    def test_implement_disabled_when_no_worktree_exists_yet(self):
        # The common case for a first IMPLEMENT attempt (design.md task 3.3
        # note) — ensure_worktree creates the directory *during* the phase
        # this contract is built before, not before it.
        self._ticket_dir('CRE-9')
        self._write_env(REPOS_ROOT=str(self.repos_root))
        c = self._contract('STEP_4', env_file=self.env_file)
        self.assertIsNone(c['allowed_paths'])
        self.assertIn('WORKTREE', c['allowed_paths_disabled_reason'])

    def test_claim_predicates_include_project_test_commands_from_env(self):
        self._write_env(REPOS_ROOT=str(self.repos_root), BE_TEST_CMD='./gradlew test')
        c = self._contract('STEP_4_5', env_file=self.env_file)  # VERIFY
        self.assertIn('./gradlew test', c['claim_predicates']['command_substrings'])
        self.assertIn('pytest', c['claim_predicates']['command_substrings'])

    def test_verify_claim_predicates_include_playwright_tool_prefix(self):
        c = self._contract('STEP_4_5')  # VERIFY
        self.assertEqual(c['claim_predicates']['tool_name_prefixes'],
                         ['mcp__playwright__'])

    def test_non_verify_phase_has_no_playwright_predicate(self):
        c = self._contract('STEP_1')
        self.assertNotIn('tool_name_prefixes', c['claim_predicates'])

    def test_write_phase_contract_writes_the_expected_file(self):
        with tempfile.TemporaryDirectory() as state_dir:
            contract = phase_dispatch.write_phase_contract(
                state_dir, self.table, 'STEP_1', 'CRE-9',
                ticket_auto_root=self.root)
            expected = Path(state_dir) / 'CRE-9-appraise-contract.json'
            self.assertTrue(expected.is_file())
            on_disk = json.loads(expected.read_text())
            self.assertEqual(on_disk, contract)

    def test_write_phase_contract_never_raises_on_unwritable_dir(self):
        # Fail-soft: a write failure costs the observer's contract-dependent
        # rules for this generation, not the spawn itself.
        contract = phase_dispatch.write_phase_contract(
            '/nonexistent/deeply/nested/dir', self.table, 'STEP_1', 'CRE-9',
            ticket_auto_root=self.root)
        self.assertEqual(contract['phase'], 'APPRAISE')

    def test_parse_env_file_reads_export_lines(self):
        self._write_env(REPOS_ROOT='/x/y', BE_TEST_CMD='pytest -x')
        env = phase_dispatch._parse_env_file(str(self.env_file))
        self.assertEqual(env['REPOS_ROOT'], '/x/y')
        self.assertEqual(env['BE_TEST_CMD'], 'pytest -x')

    def test_parse_env_file_matches_spawn_write_env_escaping(self):
        """spawn_write_env backslash-escapes \\ " $ ` (BE-4); the parser must
        return the same value `source` would, not the escaped text."""
        lib = (Path(__file__).resolve().parents[3] / 'ticket-auto-pipeline'
               / 'lib' / 'spawn-helper.sh')
        tid = f'TEST-PEF{os.getpid()}'
        value = 'mvn -Dq="a b" $(x) `y` C:\\p & z'
        scratch = Path(tempfile.mkdtemp())
        env_path = scratch / f'ticket-auto-{tid}-env.sh'
        try:
            subprocess.run(
                ['bash', '-c', 'source "$1"; spawn_write_env TICKET_ID="$2" '
                 'REPOS_ROOT=/r ISSUE_PREFIX=T BE_SERVICES=s BE_TEST_CMD="$3"',
                 '_', str(lib), tid, value],
                check=True, capture_output=True, text=True,
                env={**{k: v for k, v in os.environ.items()
                        if k != 'LINEAR_API_KEY'},
                     'TICKET_TMP_DIR': str(scratch)})
            env = phase_dispatch._parse_env_file(str(env_path))
            self.assertEqual(env['BE_TEST_CMD'], value)
            sourced = subprocess.run(
                ['bash', '-c', 'source "$1"; printf %s "$BE_TEST_CMD"', '_',
                 str(env_path)], check=True, capture_output=True,
                text=True).stdout
            self.assertEqual(sourced, value)
        finally:
            shutil.rmtree(scratch, ignore_errors=True)

    def test_parse_env_file_missing_file_returns_empty_dict(self):
        self.assertEqual(phase_dispatch._parse_env_file('/nonexistent'), {})

    def test_parse_env_file_none_returns_empty_dict(self):
        self.assertEqual(phase_dispatch._parse_env_file(None), {})


class TestNextStep(unittest.TestCase):
    """The step-transition function (task 10.1, design.md D22).

    Each test is named after the SKILL.md section / detect-resume.sh branch
    it ports, so a future reader can trace a transition back to its source
    of truth rather than trusting the Python alone.
    """

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def _done(self, verdict=''):
        return PhaseOutcome('done', verdict, 'phase-result', 'test')

    def _fail(self, verdict=''):
        return PhaseOutcome('fail', verdict, 'phase-result', 'test')

    def test_appraise_done_bug_ticket_goes_to_reproduce(self):
        r = next_step(self.table, 'STEP_1', self._done(), {}, is_bug=True)
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_1_5'))

    def test_appraise_done_non_bug_ticket_skips_reproduce(self):
        r = next_step(self.table, 'STEP_1', self._done(), {}, is_bug=False)
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_2'))

    def test_reproduce_done_goes_to_exec(self):
        r = next_step(self.table, 'STEP_1_5', self._done(), {})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_2'))

    def test_exec_done_goes_to_gate_check(self):
        r = next_step(self.table, 'STEP_2', self._done(), {})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_2_5'))

    def test_gate_check_exit_0_auto_approves_to_implement(self):
        r = next_step(self.table, 'STEP_2_5', 0, {})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_gate_check_exit_1_holds(self):
        r = next_step(self.table, 'STEP_2_5', 1, {})
        self.assertEqual((r.kind, r.hold_kind), (NEXT_HOLD, 'gate'))

    def test_gate_check_exit_1_hold_resumes_at_gate_reconcile(self):
        # The release probe (_hold_reconcile_pass) never touches position —
        # the resume target must be recorded at hold-creation time.
        r = next_step(self.table, 'STEP_2_5', 1, {})
        self.assertEqual(r.resume_step_id, 'STEP_3_5')

    def test_gate_check_exit_2_is_a_structural_terminal(self):
        r = next_step(self.table, 'STEP_2_5', 2, {})
        self.assertEqual((r.kind, r.exit_code), (NEXT_TERMINAL, 1))

    def test_step_3_alias_routes_identically_to_step_2_5(self):
        r = next_step(self.table, 'STEP_3', 0, {})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_gate_reconcile_clean_advances_to_implement(self):
        lines = ['2026-09-06T10:00:00Z|GATE|reconcile|done|clean']
        r = next_step(self.table, 'STEP_3_5', self._done(), {}, log_lines=lines)
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_gate_reconcile_clean_answers_recorded_advances(self):
        # human-cost-evidence D5: the clean-recorded result logs a longer
        # text; it is still a clean pass, and an `amended #N` info line
        # before it is not a completion.
        lines = ['2026-09-06T10:00:00Z|GATE|reconcile|info|amended #1',
                 '2026-09-06T10:00:01Z|GATE|reconcile|done|clean — answers recorded']
        r = next_step(self.table, 'STEP_3_5', self._done(), {}, log_lines=lines)
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_gate_reconcile_held_again_holds(self):
        lines = ['2026-09-06T10:00:00Z|GATE|reconcile|done|cycle#1|held: still open']
        r = next_step(self.table, 'STEP_3_5', self._done(), {}, log_lines=lines)
        self.assertEqual((r.kind, r.hold_kind), (NEXT_HOLD, 'gate'))
        self.assertEqual(r.resume_step_id, 'STEP_3_5')

    def test_a_failed_gate_reconcile_with_no_result_line_ends_the_run(self):
        """A reconcile worker that failed and wrote no `GATE|reconcile|done`
        line has not finished the step: detect-resume.sh never reaches the
        implement step from such a log. The run ends, with no hold that the
        next gate probe would release and start again. A clean exit with no
        line advances as before, and so does a clean line."""
        failed = PhaseOutcome('fail', '', 'exit-code', 'exit 1')
        r = next_step(self.table, 'STEP_3_5', failed, {}, log_lines=[])
        self.assertEqual(r.kind, NEXT_TERMINAL)
        self.assertEqual(r.exit_code, 1)
        self.assertEqual(r.gate_stop_code, 'GATE_RECONCILE_NO_RESULT')
        self.assertIn('no result line', r.detail)
        r = next_step(self.table, 'STEP_3_5', self._done(), {}, log_lines=[])
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))
        clean = ['2026-09-06T10:00:01Z|GATE|reconcile|done|clean']
        r = next_step(self.table, 'STEP_3_5', failed, {}, log_lines=clean)
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_gate_reconcile_exhausted_is_terminal(self):
        r = next_step(self.table, 'STEP_3_5', self._done(), {'RECONCILE_CYCLE': 3},
                      log_lines=[])
        self.assertEqual(r.kind, NEXT_TERMINAL)
        self.assertEqual(r.gate_stop_code, 'RECONCILE_EXHAUSTED')

    def test_implement_done_goes_to_verify(self):
        r = next_step(self.table, 'STEP_4', self._done(), {})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4_5'))

    def test_verify_pass_advances_to_pr_review(self):
        r = next_step(self.table, 'STEP_4_5', self._done('PASS'), {'VERIFY_ATTEMPTS': 0})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4_6'))

    def test_verify_fail_under_cap_retries_implement(self):
        r = next_step(self.table, 'STEP_4_5', self._fail('FAIL'), {'VERIFY_ATTEMPTS': 0})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    _VERIFY_HOLD = ('T|META|human-hold|waiting|{"schema_version":1,'
                    '"phase":"VERIFY","reason":"APPROVAL_REQUIRED",'
                    '"blocks":"notes.md#Verification-Plan","supersedes":"",'
                    '"questions":[{"id":1,"text":"q"}],'
                    '"parse_status":"ok","parse_error":""}')

    _ANCHOR = 'T|META|phase-route-anchor|info|VERIFY attempt=1'
    _BLOCK_REC = ('T|META|phase-result|info|{"schema_version":1,'
                  '"phase":"VERIFY","verifier":"playwright_uat",'
                  '"claimed_verdict":"BLOCK","criteria_met":4,'
                  '"criteria_total":5,"attempt":1,"evidence":"ran",'
                  '"unaddressed":"AC1","extra":{},"parse_status":"ok",'
                  '"parse_error":""}')

    @property
    def _HELD(self):
        return [self._ANCHOR, self._BLOCK_REC, self._VERIFY_HOLD]

    def test_verify_block_with_hold_holds_for_a_person(self):
        # #1006: no re-implement, no cap; the release resumes VERIFY.
        r = next_step(self.table, 'STEP_4_5', self._fail('BLOCK'),
                      {'VERIFY_ATTEMPTS': 2}, log_lines=self._HELD)
        self.assertEqual((r.kind, r.hold_kind, r.resume_step_id),
                         (NEXT_HOLD, phase_dispatch.HOLD_KIND_HUMAN,
                          'STEP_4_5'))

    def test_verify_block_without_hold_retries_implement(self):
        # No valid hold record: the BLOCK fails like a FAIL.
        invalid = self._VERIFY_HOLD.replace('"parse_status":"ok"',
                                            '"parse_status":"invalid"')
        for lines in ([], [self._ANCHOR, self._BLOCK_REC, invalid],
                      [self._BLOCK_REC, self._VERIFY_HOLD, self._ANCHOR]):
            with self.subTest(lines=lines):
                r = next_step(self.table, 'STEP_4_5', self._fail('BLOCK'),
                              {'VERIFY_ATTEMPTS': 0}, log_lines=lines)
                self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_verify_fail_with_a_hold_line_still_retries(self):
        r = next_step(self.table, 'STEP_4_5', self._fail('FAIL'),
                      {'VERIFY_ATTEMPTS': 0}, log_lines=self._HELD)
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_verify_fail_rounds_with_hold_records_exhaust(self):
        # Review S1: a FAIL with a (forged) hold record counts, so the
        # rounds end in VERIFY_EXHAUSTED, never an endless retry.
        lines, decisions = [], []
        fail_rec = self._BLOCK_REC.replace('"BLOCK"', '"FAIL"')
        for _ in range(5):
            lines += ['T|VERIFY|verify|waiting|Agent launched', self._ANCHOR,
                      fail_rec, self._VERIFY_HOLD,
                      'T|VERIFY|verify|fail|FAIL forged']
            n = resolve_loop_counters(lines)['VERIFY_ATTEMPTS']
            r = next_step(self.table, 'STEP_4_5', self._fail('FAIL'),
                          {'VERIFY_ATTEMPTS': n}, log_lines=lines[-5:])
            decisions.append(r.kind)
            if r.kind == NEXT_TERMINAL:
                self.assertEqual(r.gate_stop_code, 'VERIFY_EXHAUSTED')
                break
            lines.append('T|IMPLEMENT|implement|done|re')
        self.assertEqual(decisions[-1], NEXT_TERMINAL)
        self.assertLess(len(decisions), 5)

    def test_verify_fail_at_cap_is_exhausted(self):
        r = next_step(self.table, 'STEP_4_5', self._fail('FAIL'), {'VERIFY_ATTEMPTS': 2})
        self.assertEqual(r.kind, NEXT_TERMINAL)
        self.assertEqual(r.gate_stop_code, 'VERIFY_EXHAUSTED')

    def test_pr_review_ok_advances_to_document(self):
        r = next_step(self.table, 'STEP_4_6', self._done('OK'), {'ITERATION': 0})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_5'))

    def test_pr_review_warn_under_cap_goes_to_pr_iterate(self):
        r = next_step(self.table, 'STEP_4_6', self._done('WARN'), {'ITERATION': 0})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, PR_ITERATE))

    def test_pr_review_warn_at_cap_is_exhausted(self):
        r = next_step(self.table, 'STEP_4_6', self._done('WARN'), {'ITERATION': 3})
        self.assertEqual(r.kind, NEXT_TERMINAL)
        self.assertEqual(r.gate_stop_code, 'PR_REVIEW_EXHAUSTED')

    def test_pr_review_block_is_terminal(self):
        r = next_step(self.table, 'STEP_4_6', self._fail('BLOCK'), {'ITERATION': 0})
        self.assertEqual(r.kind, NEXT_TERMINAL)

    def test_pr_review_post_spawn_fail_is_a_named_gate_stop(self):
        # #1012 review S1: a review not passed for want of post-spawn's own
        # record stops with a code, so the outcome and the notice name it.
        result = PhaseOutcome('fail', '', 'post-spawn', 'post-spawn failed')
        r = next_step(self.table, 'STEP_4_6', result, {'ITERATION': 0})
        self.assertEqual((r.kind, r.exit_code, r.gate_stop_code),
                         (NEXT_TERMINAL, 1, 'PR_REVIEW_POST_SPAWN_FAILED'))
        self.assertEqual(r.detail, 'post-spawn failed')
        self.assertFalse(r.already_logged)

    def test_pr_review_record_must_follow_the_route_anchor(self):
        # #1012 review M1: only a record after post-spawn's anchor is its.
        rec = ('2026-10-01T00:00:01Z|META|phase-result|info|'
               '{"phase":"PR-REVIEW","claimed_verdict":"PASS",'
               '"parse_status":"ok"}')
        anchor = ('2026-10-01T00:00:02Z|META|phase-route-anchor|info|'
                  'PR-REVIEW attempt=1')
        verify_anchor = anchor.replace('|PR-REVIEW ', '|VERIFY ')
        after = phase_dispatch.review_record_after_anchor
        self.assertTrue(after('PR-REVIEW', [anchor, rec]))
        self.assertTrue(after('PR-REVIEW', [rec, anchor, rec]))
        self.assertFalse(after('PR-REVIEW', [rec, anchor]))
        self.assertFalse(after('PR-REVIEW', [rec]))
        self.assertFalse(after('PR-REVIEW', [anchor]))
        self.assertFalse(after('PR-REVIEW', []))
        self.assertFalse(after('PR-REVIEW', [verify_anchor, rec]))

    def test_pr_iterate_done_goes_back_to_implement(self):
        r = next_step(self.table, PR_ITERATE, self._done(), {})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_4'))

    def test_document_and_wiki_maintenance_skip_pr_comment_reconciliation(self):
        # D22: STEP_5_5 is deliberately not ported — always advance to STEP_6.
        r = next_step(self.table, 'STEP_5', self._done(), {})
        self.assertEqual((r.kind, r.step_id), (NEXT_ADVANCE, 'STEP_6'))

    def test_report_is_the_terminal_success(self):
        r = next_step(self.table, 'STEP_6', self._done(), {})
        self.assertEqual((r.kind, r.exit_code, r.gate_stop_code),
                        (NEXT_TERMINAL, 0, ''))

    def test_unknown_step_id_raises(self):
        with self.assertRaises(DispatchTableError):
            next_step(self.table, 'STEP_NOPE', self._done(), {})


class TestPrIterateRow(unittest.TestCase):
    """`PR_ITERATE` is a table row (phase-dispatch-complete, design D11)."""

    # What the removed `build_pr_iterate_spawn('TST-9', LOG, env_file=ENV,
    # extra_env={'FLEET_GENERATION': '3'})` returned, frozen here. The row
    # must build the same spawn.
    LOG = '/tmp/x-pipeline.log'
    ENV = '/tmp/x-env.sh'
    OLD = {
        'step_id': 'PR_ITERATE', 'step': 'pr-iterate', 'phase': 'PR-REVIEW',
        'skill': '/ticket-auto-pipeline:ticket-pr-iterate',
        'prompt': '/ticket-auto-pipeline:ticket-pr-iterate TST-9. '
                  'Apply the requested changes from the PR review.',
        'env': {'TAP_LOG': LOG, 'HB_LOG_FILE': '', 'HUSKY': '0',
                'FLEET_TICKET_ID': 'TST-9', 'FLEET_PHASE': 'PR-REVIEW',
                'FLEET_STEP': 'pr-iterate',
                'FLEET_DISPATCH_STEP_ID': 'PR_ITERATE',
                'FLEET_TICKET_ENV_FILE': ENV, 'FLEET_GENERATION': '3'},
        'attempt': None, 'loop_bearing': True, 'next_phase': 'PR-REVIEW',
        'agent': None,
    }

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def test_the_row_builds_the_spawn_the_old_builder_built(self):
        spawn = build_phase_spawn(
            self.table, PR_ITERATE, 'TST-9', self.LOG, env_file=self.ENV,
            extra_env={'FLEET_GENERATION': '3'})
        got = spawn._asdict()
        # The one difference: every row-built spawn names the claude log,
        # empty when there is none.
        self.assertEqual(got['env'].pop('CLAUDE_LOG_FILE'), '')
        self.assertEqual(got, self.OLD)

    def test_the_row_is_not_rendered_and_not_a_resume_target(self):
        row = self.table.get(PR_ITERATE)
        self.assertIs(row['render'], False)
        self.assertEqual(row['aliases'], [])
        self.assertEqual(row['spawn']['extra_flags'], '')

    def test_the_old_builder_is_gone(self):
        import fleetd.phase_dispatch as mod
        self.assertFalse(hasattr(mod, 'build_pr_iterate_spawn'))

    def test_a_null_extra_flags_still_means_the_default_flags(self):
        spawn = build_phase_spawn(self.table, 'STEP_4_6', 'TST-9', self.LOG)
        self.assertIn('--from-auto', spawn.prompt)


class TestResolveTicketType(unittest.TestCase):
    """Manifest-only (tracker-planner-and-fallback-cutover, task 3.10). The
    live `get_issue` fallback this used to have is retired; every case here
    uses a real `manifest-read.sh` (copied from the real lib dir, not a fake
    stub) and a `linear-api.sh` stub that raises if ever invoked, proving no
    live read happens."""

    def _repos_root_with_manifest(self, repos_root, tid, initiative, manifest_fields):
        init_dir = Path(repos_root) / '.ticket-auto' / 'initiatives' / initiative
        (init_dir / 'tickets' / tid / 'planner').mkdir(parents=True)
        index_dir = Path(repos_root) / '.ticket-auto' / 'initiatives' / '_index'
        index_dir.mkdir(parents=True, exist_ok=True)
        (index_dir / f'{tid}.initiative').write_text(f'{initiative}\n')
        (init_dir / 'tickets' / tid / 'planner' / 'manifest.json').write_text(
            json.dumps(manifest_fields))

    def _lib_dir(self, tmp):
        lib_dir = Path(tmp)
        real_manifest_read = (
            Path(__file__).resolve().parents[3]
            / 'ticket-auto-pipeline' / 'lib' / 'manifest-read.sh'
        )
        (lib_dir / 'manifest-read.sh').write_text(real_manifest_read.read_text())
        # manifest-read.sh reads no manifest without wz_guard (log-dir.sh).
        (lib_dir / 'log-dir.sh').write_text(
            real_manifest_read.with_name('log-dir.sh').read_text())
        (lib_dir / 'linear-api.sh').write_text(
            'get_issue() { echo "get_issue: should not be called" >&2; exit 1; }\n')
        return lib_dir

    def test_missing_lib_returns_none_not_raise(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertIsNone(resolve_ticket_type('CRE-9', lib_dir=tmp))

    def test_manifest_resolved_without_live_read(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as repos_root:
            lib_dir = self._lib_dir(tmp)
            self._repos_root_with_manifest(
                repos_root, 'CRE-9', 'INIT-1',
                {'type': 'security', 'initiative': 'INIT-1', 'blocked_by': [], 'dispatch': False})

            with mock.patch.dict(os.environ, {'REPOS_ROOT': repos_root}):
                self.assertEqual(resolve_ticket_type('CRE-9', lib_dir=str(lib_dir)), 'security')

    def test_manifest_with_no_type_field_returns_none(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as repos_root:
            lib_dir = self._lib_dir(tmp)
            self._repos_root_with_manifest(
                repos_root, 'CRE-9', 'INIT-1',
                {'initiative': 'INIT-1', 'blocked_by': [], 'dispatch': False})

            with mock.patch.dict(os.environ, {'REPOS_ROOT': repos_root}):
                self.assertIsNone(resolve_ticket_type('CRE-9', lib_dir=str(lib_dir)))

    def test_manifest_absent_returns_none_not_live_read(self):
        with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryDirectory() as repos_root:
            lib_dir = self._lib_dir(tmp)

            with mock.patch.dict(os.environ, {'REPOS_ROOT': repos_root}):
                self.assertIsNone(resolve_ticket_type('CRE-9', lib_dir=str(lib_dir)))


class TestResolveTicketComplexity(unittest.TestCase):
    """`ticket-dir.sh` + `notes-parse.sh` shelled out to, never reimplemented
    (task 10.1.7)."""

    def _workspace(self, tmp, tid, notes_body):
        repos_root = Path(tmp)
        ticket_dir = repos_root / f'{tid}--test-ticket'
        ticket_dir.mkdir()
        (ticket_dir / 'notes.md').write_text(notes_body)
        return str(repos_root)

    def test_resolves_simple(self):
        with tempfile.TemporaryDirectory() as tmp:
            repos_root = self._workspace(
                tmp, 'CRE-9', '## Complexity\n**Score:** simple\n')
            self.assertEqual(
                resolve_ticket_complexity('CRE-9', repos_root=repos_root,
                                          lib_dir=str(TICKET_AUTO_LIB)),
                'simple')

    def test_resolves_complex(self):
        with tempfile.TemporaryDirectory() as tmp:
            repos_root = self._workspace(
                tmp, 'CRE-9', '## Complexity\n**Score:** complex\n')
            self.assertEqual(
                resolve_ticket_complexity('CRE-9', repos_root=repos_root,
                                          lib_dir=str(TICKET_AUTO_LIB)),
                'complex')

    def test_no_workspace_directory_returns_empty_not_raise(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(
                resolve_ticket_complexity('CRE-9', repos_root=tmp,
                                          lib_dir=str(TICKET_AUTO_LIB)), '')

    def test_no_complexity_section_returns_empty_not_raise(self):
        with tempfile.TemporaryDirectory() as tmp:
            repos_root = self._workspace(tmp, 'CRE-9', '# Notes\nno score here\n')
            self.assertEqual(
                resolve_ticket_complexity('CRE-9', repos_root=repos_root,
                                          lib_dir=str(TICKET_AUTO_LIB)), '')

    def test_missing_lib_returns_empty_not_raise(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(
                resolve_ticket_complexity('CRE-9', repos_root=tmp,
                                          lib_dir=tmp), '')


class TestResolveTicketComplexityTicketsRoot(unittest.TestCase):
    """The class is read where the worker made the workspace: the tickets
    root first, then REPOS_ROOT."""

    def _roots(self, tmp, where):
        tickets, repos = Path(tmp) / 'project', Path(tmp) / 'repos'
        tickets.mkdir()
        repos.mkdir()
        tdir = (tickets if where == 'tickets' else repos) / 'CRE-9--t'
        tdir.mkdir()
        (tdir / 'notes.md').write_text('## Complexity\n**Score:** simple\n')
        return str(tickets), str(repos)

    def _class(self, tickets, repos):
        return resolve_ticket_complexity('CRE-9', repos_root=repos,
                                         lib_dir=str(TICKET_AUTO_LIB),
                                         tickets_root=tickets)

    def test_two_folders_found_under_the_tickets_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            tickets, repos = self._roots(tmp, 'tickets')
            self.assertEqual(self._class(tickets, repos), 'simple')

    def test_the_old_call_is_unchanged(self):
        # The call origin/main makes: REPOS_ROOT alone.
        with tempfile.TemporaryDirectory() as tmp:
            tickets, repos = self._roots(tmp, 'repos')
            self.assertEqual(resolve_ticket_complexity(
                'CRE-9', repos_root=repos, lib_dir=str(TICKET_AUTO_LIB)),
                'simple')
            self.assertEqual(resolve_ticket_complexity(
                'CRE-9', repos_root=tickets, lib_dir=str(TICKET_AUTO_LIB)),
                '')

    def test_repos_root_only_is_still_found(self):
        with tempfile.TemporaryDirectory() as tmp:
            tickets, repos = self._roots(tmp, 'repos')
            self.assertEqual(self._class(tickets, repos), 'simple')

    def test_equal_folders_match_the_old_call(self):
        with tempfile.TemporaryDirectory() as tmp:
            _, repos = self._roots(tmp, 'repos')
            old = resolve_ticket_complexity(
                'CRE-9', repos_root=repos, lib_dir=str(TICKET_AUTO_LIB))
            self.assertEqual(self._class(repos, repos), old)
            self.assertEqual(self._class('', repos), old)

    def test_the_merge_inputs_pass_the_tickets_root(self):
        from fleetd import orchestration
        with mock.patch.object(orchestration.phase_dispatch,
                               'resolve_ticket_complexity',
                               return_value='simple') as res:
            try:
                orchestration.gather_merge_inputs(
                    {'tid': 'CRE-9', 'REPOS_ROOT': '/r',
                     'tickets_root': '/t'}, lib_dir=str(TICKET_AUTO_LIB))
            except Exception:  # noqa: BLE001 - only the call is checked
                pass
        self.assertEqual(res.call_args.kwargs.get('tickets_root'), '/t')
        self.assertEqual(res.call_args.args[:2], ('CRE-9', '/r'))


class TestNeedsRetro(unittest.TestCase):
    """STEP_6's 5-condition retro auto-trigger, ported from SKILL.md
    (task 10.1.6)."""

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)

    def _log(self, tmp, lines):
        path = Path(tmp) / 'CRE-1-pipeline.log'
        path.write_text('\n'.join(lines) + ('\n' if lines else ''))
        return str(path)

    def _clean_success_lines(self):
        return [
            '2026-09-06T10:00:00Z|VERIFY|verify|done|PASS (1 attempts)',
            '2026-09-06T10:01:00Z|PR-REVIEW|pr-review|done|OK',
        ]

    def test_a_clean_success_run_does_not_trigger(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(tmp, self._clean_success_lines())
            decision = needs_retro(self.table, log_file)
        self.assertFalse(decision.needed)
        self.assertEqual(decision.reasons, ())
        self.assertFalse(decision.drift_detected)

    def test_a_gate_stop_line_triggers(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(
                tmp, self._clean_success_lines() +
                ['2026-09-06T10:02:00Z|META|gate-stop|fail|VERIFY_EXHAUSTED'])
            decision = needs_retro(self.table, log_file)
        self.assertTrue(decision.needed)
        self.assertIn(RETRO_REASON_GATE_STOP, decision.reasons)

    def test_missing_verify_pass_triggers(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(
                tmp, ['2026-09-06T10:01:00Z|PR-REVIEW|pr-review|done|OK'])
            decision = needs_retro(self.table, log_file)
        self.assertTrue(decision.needed)
        self.assertIn(RETRO_REASON_NO_SUCCESS, decision.reasons)

    def test_missing_pr_review_ok_triggers(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(
                tmp,
                ['2026-09-06T10:00:00Z|VERIFY|verify|done|PASS (1 attempts)'])
            decision = needs_retro(self.table, log_file)
        self.assertTrue(decision.needed)
        self.assertIn(RETRO_REASON_NO_SUCCESS, decision.reasons)

    def test_a_pr_review_warn_verdict_does_not_satisfy_the_ok_check(self):
        # PR-REVIEW's own verdict tokens are OK/WARN/BLOCK, never PASS — the
        # bug this condition exists to catch (GitHub #149) was exactly a
        # check that could never distinguish a real success from any other
        # outcome.
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(
                tmp, [
                    '2026-09-06T10:00:00Z|VERIFY|verify|done|PASS (1 attempts)',
                    '2026-09-06T10:01:00Z|PR-REVIEW|pr-review|done|WARN',
                ])
            decision = needs_retro(self.table, log_file)
        self.assertTrue(decision.needed)
        self.assertIn(RETRO_REASON_NO_SUCCESS, decision.reasons)

    def test_a_heartbeat_fallback_event_triggers_and_reports_drift(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(tmp, self._clean_success_lines())
            hb_file = Path(tmp) / 'CRE-1-heartbeat.log'
            hb_file.write_text(
                '2026-09-06T10:00:30Z|fallback|uat-url|warn|no CLAUDE.md '
                'UAT_URL, falling back to localhost\n')
            decision = needs_retro(self.table, log_file,
                                   hb_log_file=str(hb_file))
        self.assertTrue(decision.needed)
        self.assertIn(RETRO_REASON_FALLBACK, decision.reasons)
        self.assertTrue(decision.drift_detected)

    def test_a_missing_heartbeat_file_is_not_an_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(tmp, self._clean_success_lines())
            decision = needs_retro(
                self.table, log_file,
                hb_log_file=str(Path(tmp) / 'nonexistent.log'))
        self.assertFalse(decision.needed)
        self.assertFalse(decision.drift_detected)

    def test_verify_exhausted_anywhere_triggers_as_a_safety_net(self):
        # Condition 4 is deliberately redundant with condition 1 — a
        # gate-stop line written inside an agent sub-shell may not be
        # visible to the router's own file descriptor.
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(
                tmp, ['2026-09-06T10:02:00Z|META|note|info|VERIFY_EXHAUSTED '
                     'mentioned mid-message'])
            decision = needs_retro(self.table, log_file)
        self.assertTrue(decision.needed)
        self.assertIn(RETRO_REASON_VERIFY_EXHAUSTED, decision.reasons)

    def test_an_explicit_verify_fail_line_triggers(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(
                tmp,
                ['2026-09-06T10:00:00Z|VERIFY|verify|fail|no UI to test'])
            decision = needs_retro(self.table, log_file)
        self.assertTrue(decision.needed)
        self.assertIn(RETRO_REASON_VERIFY_FAIL, decision.reasons)

    def test_a_missing_pipeline_log_is_not_an_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            decision = needs_retro(self.table,
                                   str(Path(tmp) / 'nonexistent.log'))
        # No lines to read means every positive-marker check fails closed,
        # which is itself a trigger (condition 2) — matches grep -q's own
        # behaviour against a file it cannot read.
        self.assertTrue(decision.needed)
        self.assertEqual(decision.reasons, (RETRO_REASON_NO_SUCCESS,))

    def test_multiple_conditions_all_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            log_file = self._log(
                tmp, [
                    '2026-09-06T10:00:00Z|META|gate-stop|fail|VERIFY_EXHAUSTED',
                    '2026-09-06T10:01:00Z|VERIFY|verify|fail|timeout',
                ])
            decision = needs_retro(self.table, log_file)
        self.assertEqual(
            decision.reasons,
            (RETRO_REASON_GATE_STOP, RETRO_REASON_NO_SUCCESS,
             RETRO_REASON_VERIFY_EXHAUSTED, RETRO_REASON_VERIFY_FAIL))


class TestResolveLoopCounters(unittest.TestCase):
    """The four loop-cap counters, derived from the log (task 10.1.8)."""

    def test_empty_log_is_all_zero(self):
        counters = resolve_loop_counters([])
        self.assertEqual(counters, {
            'RECONCILE_CYCLE': 0, 'VERIFY_ATTEMPTS': 0,
            'ITERATION': 0, 'PR_FEEDBACK_CYCLE': 0,
        })

    def test_reconcile_cycle_counts_gate_reconcile_done_cycle_lines(self):
        lines = [
            '2026-09-06T10:00:00Z|GATE|reconcile|done|cycle#1',
            '2026-09-06T10:05:00Z|GATE|reconcile|done|cycle#2',
            '2026-09-06T10:06:00Z|GATE|gate|fail|held: gate',
        ]
        self.assertEqual(resolve_loop_counters(lines)['RECONCILE_CYCLE'], 2)

    def test_reconcile_cycle_counts_each_cycle_once_despite_router_echo(self):
        # Agent line + router spawn_agent_post echo per cycle, split by META
        # lines that defeat the last-line dup guard. Mirrors
        # test-detect-resume.sh's case of the same name — the two counters
        # must agree.
        lines = [
            '2026-09-06T10:00:03Z|GATE|reconcile|done|cycle#1|held: open',
            '2026-09-06T10:00:04Z|META|tokens|info|GATE:1/2/3/4',
            '2026-09-06T10:00:05Z|GATE|reconcile|done|cycle#1 held: open',
            '2026-09-06T10:00:06Z|GATE|reconcile|done|cycle#2|held: still',
            '2026-09-06T10:00:07Z|META|tokens|info|GATE:1/2/3/4',
            '2026-09-06T10:00:08Z|GATE|reconcile|done|cycle#2 held: still',
        ]
        self.assertEqual(resolve_loop_counters(lines)['RECONCILE_CYCLE'], 2)

    def test_verify_attempts_counts_verify_fail_lines(self):
        lines = [
            '2026-09-06T10:00:00Z|VERIFY|verify|waiting|Agent launched',
            '2026-09-06T10:00:30Z|VERIFY|verify|fail|timeout',
            '2026-09-06T10:00:40Z|IMPLEMENT|implement|done|re-implemented',
            '2026-09-06T10:01:00Z|VERIFY|verify|fail|assertion mismatch',
            '2026-09-06T10:02:00Z|VERIFY|verify|done|PASS (2 attempts)',
        ]
        self.assertEqual(resolve_loop_counters(lines)['VERIFY_ATTEMPTS'], 2)

    # #573/#572 fixtures — each also checked against the bash implementation
    # (verify-checkpoint.sh) below, so the two counters cannot diverge.
    _SYNTH_LOG = [
        'T|VERIFY|verify|waiting|Agent launched',
        'T|VERIFY|verify|fail|zombie-detected: VERIFY verify',
        'T|VERIFY|verify|waiting|Agent launched',
        'T|VERIFY|verify|fail|operator-stopped: VERIFY verify',
    ]
    _RESET_LOG = [
        'T|VERIFY|verify|waiting|Agent launched',
        'T|VERIFY|verify|fail|FAIL a',
        'T|IMPLEMENT|implement|waiting|Agent launched',
        'T|VERIFY|verify|waiting|Agent launched',
        'T|VERIFY|verify|fail|FAIL b',
        'T|META|verify-attempts-reset|info|env repaired',
        'T|VERIFY|verify|waiting|Agent launched',
        'T|VERIFY|verify|fail|FAIL c',
    ]
    # (log lines, control-file lines, expected attempts)
    _ANCHOR = 'T|META|phase-route-anchor|info|VERIFY attempt=1'
    _BLOCK_REC = ('T|META|phase-result|info|{"schema_version":1,'
                  '"phase":"VERIFY","verifier":"playwright_uat",'
                  '"claimed_verdict":"BLOCK","criteria_met":4,'
                  '"criteria_total":5,"attempt":1,"evidence":"ran",'
                  '"unaddressed":"AC1","extra":{},"parse_status":"ok",'
                  '"parse_error":""}')
    _HOLD_REC = ('T|META|human-hold|waiting|{"schema_version":1,'
                 '"phase":"VERIFY","reason":"APPROVAL_REQUIRED",'
                 '"blocks":"notes.md#Verification-Plan","supersedes":"",'
                 '"questions":[{"id":1,"text":"q"}],'
                 '"parse_status":"ok","parse_error":""}')
    _HELD_BRACKET = (_ANCHOR, _BLOCK_REC, _HOLD_REC)

    _VERIFY_ATTEMPT_FIXTURES = [
        # duplicate terminal lines within one attempt count once
        ([
            'T|VERIFY|verify|waiting|Agent launched',
            'T|VERIFY|verify|fail|criterion 2 not met',
            'T|META|tokens|info|VERIFY:1/2/3/4',
            'T|VERIFY|verify|fail|FAIL — criterion 2 not met',
        ], [], 1),
        # recorded synthetic closes are never attempts
        (_SYNTH_LOG, ['synthetic|2', 'synthetic|4'], 0),
        # trust boundary: the same closes without a record (agent-written) count
        (_SYNTH_LOG, [], 2),
        # trust boundary: a reset line in the log alone resets nothing
        (_RESET_LOG, [], 3),
        # an operator control-file reset after line 6 zeroes the count
        (_RESET_LOG, ['reset|6|t|env repaired'], 1),
        # at most VERIFY_RESET_MAX (2) resets are honoured
        (_RESET_LOG, ['reset|2|t|a', 'reset|2|t|b', 'reset|8|t|c'], 2),
        # #865: an attempt that wrote an env gate-stop is not an attempt;
        # the next attempt, with no env block, counts again
        ([
            'T|VERIFY|verify|waiting|Agent launched',
            'T|META|gate-stop|fail|VERIFY_ENV_NOT_STARTED — nothing answers',
            'T|VERIFY|verify|fail|FAIL — stack down',
            'T|VERIFY|verify|waiting|Agent launched',
            'T|META|gate-stop|fail|VERIFY_SEED_FAILED — seed exited 2',
            'T|VERIFY|verify|fail|FAIL — seed',
            'T|VERIFY|verify|waiting|Agent launched',
            'T|VERIFY|verify|fail|FAIL — criterion 1 not met',
        ], [], 1),
        # #989: a VERIFY_WORKTREE_NONE gate-stop is an environment block;
        # its warning line is not
        ([
            'T|VERIFY|verify|waiting|Agent launched',
            'T|META|gate-stop|fail|VERIFY_WORKTREE_NONE — b has commits in a',
            'T|VERIFY|verify|fail|FAIL — no worktree',
            'T|VERIFY|verify|waiting|Agent launched',
            'T|META|gate-warn|warn|VERIFY_WORKTREE_NONE — none of x',
            'T|VERIFY|verify|fail|FAIL — criterion 1 not met',
        ], [], 1),
        # #1006: a held BLOCK (route anchor, then a parsed BLOCK record and a
        # hold record) is not an attempt, in router order (hold before the
        # fail line) or fleetd order (after it). Not held, so counted: a
        # FAIL record with a hold, a hold before the anchor, an invalid or
        # another phase's hold.
        ([
            'T|VERIFY|verify|waiting|Agent launched',
            'T|VERIFY|verify|fail|FAIL a',
            'T|IMPLEMENT|implement|done|re',
            'T|VERIFY|verify|waiting|Agent launched',
            *_HELD_BRACKET,
            'T|VERIFY|verify|fail|BLOCK',
            'T|VERIFY|verify|waiting|Agent launched',
            'T|VERIFY|verify|fail|BLOCK',
            *_HELD_BRACKET,
            'T|VERIFY|verify|waiting|Agent launched',
            _ANCHOR, _BLOCK_REC.replace('"BLOCK"', '"FAIL"'), _HOLD_REC,
            'T|VERIFY|verify|fail|FAIL forged',
            'T|VERIFY|verify|waiting|Agent launched',
            _BLOCK_REC, _HOLD_REC, _ANCHOR,
            'T|VERIFY|verify|fail|BLOCK early',
            'T|VERIFY|verify|waiting|Agent launched',
            _ANCHOR, _BLOCK_REC,
            _HOLD_REC.replace('"parse_status":"ok"', '"parse_status":"invalid"'),
            'T|VERIFY|verify|fail|BLOCK b',
            'T|VERIFY|verify|waiting|Agent launched',
            _ANCHOR, _BLOCK_REC,
            _HOLD_REC.replace('"phase":"VERIFY"', '"phase":"IMPLEMENT"'),
            'T|VERIFY|verify|fail|FAIL c',
        ], [], 5),
        # re-check: a BLOCK record, the hold, then a FAIL record in one
        # bracket counts (classify_phase reads the last record); five such
        # rounds count five, so they exhaust in both
        ([
            'T|VERIFY|verify|waiting|Agent launched',
            _ANCHOR, _BLOCK_REC, _HOLD_REC,
            _BLOCK_REC.replace('"BLOCK"', '"FAIL"'),
            'T|VERIFY|verify|fail|FAIL',
            'T|IMPLEMENT|implement|done|re'] * 5, [], 5),
        # review S1: five FAIL rounds each with a hold record count five
        # (exhaustion, never an endless retry)
        ([
            'T|VERIFY|verify|waiting|Agent launched',
            _ANCHOR, _BLOCK_REC.replace('"BLOCK"', '"FAIL"'), _HOLD_REC,
            'T|VERIFY|verify|fail|FAIL forged',
            'T|IMPLEMENT|implement|done|re'] * 5, [], 5),
        # another gate-stop code, or a longer code sharing the prefix, counts
        ([
            'T|VERIFY|verify|waiting|Agent launched',
            'T|META|gate-stop|fail|ADR_CONFLICT',
            'T|VERIFY|verify|fail|FAIL a',
            'T|VERIFY|verify|waiting|Agent launched',
            'T|META|gate-stop|fail|VERIFY_SEED_FAILED_EXTRA',
            'T|VERIFY|verify|fail|FAIL b',
        ], [], 2),
    ]

    def test_verify_attempts_per_attempt_rules(self):
        for lines, ctl, expected in self._VERIFY_ATTEMPT_FIXTURES:
            with self.subTest(lines=lines, ctl=ctl):
                self.assertEqual(
                    resolve_loop_counters(lines, ctl)['VERIFY_ATTEMPTS'],
                    expected)

    def test_read_verify_ctl(self):
        with tempfile.TemporaryDirectory() as d:
            log = Path(d) / 'T-pipeline.log'
            self.assertEqual(phase_dispatch.read_verify_ctl(str(log)), [])
            Path(f'{log}.verify-ctl').write_text('synthetic|3\n')
            self.assertEqual(phase_dispatch.read_verify_ctl(str(log)),
                             ['synthetic|3'])

    def test_verify_attempts_parity_with_bash(self):
        script = (REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
                  / 'verify-checkpoint.sh')
        env = {k: v for k, v in os.environ.items() if k != 'VERIFY_RESET_MAX'}
        for lines, ctl, _ in self._VERIFY_ATTEMPT_FIXTURES:
            with self.subTest(lines=lines, ctl=ctl), \
                    tempfile.TemporaryDirectory() as d:
                log = Path(d) / 'T-pipeline.log'
                log.write_text('\n'.join(lines) + '\n')
                if ctl:
                    Path(f'{log}.verify-ctl').write_text('\n'.join(ctl) + '\n')
                out = subprocess.run(
                    ['bash', str(script), 'attempts', str(log)],
                    capture_output=True, text=True, check=True,
                    env=env).stdout
                self.assertEqual(
                    int(out.strip()),
                    resolve_loop_counters(lines, ctl)['VERIFY_ATTEMPTS'])

    def test_iteration_counts_pr_review_done_warn_lines(self):
        lines = [
            '2026-09-06T10:00:00Z|PR-REVIEW|pr-review|done|WARN',
            '2026-09-06T10:01:00Z|PR-REVIEW|pr-iterate|done|',
            '2026-09-06T10:02:00Z|PR-REVIEW|pr-review|done|OK',
        ]
        self.assertEqual(resolve_loop_counters(lines)['ITERATION'], 1)

    def test_pr_feedback_cycle_counts_pr_reconcile_done_cycle_lines(self):
        lines = [
            '2026-09-06T10:00:00Z|PR-REVIEW|pr-reconcile|done|cycle#1',
            '2026-09-06T10:01:00Z|PR-REVIEW|pr-reconcile|done|cycle#2',
            '2026-09-06T10:02:00Z|PR-REVIEW|pr-reconcile|done|cycle#3',
        ]
        self.assertEqual(resolve_loop_counters(lines)['PR_FEEDBACK_CYCLE'], 3)

    def test_counters_are_independent_of_each_other(self):
        lines = (
            ['2026-09-06T10:00:00Z|GATE|reconcile|done|cycle#1'] * 1
            + ['2026-09-06T10:01:00Z|VERIFY|verify|waiting|Agent launched',
               '2026-09-06T10:01:00Z|VERIFY|verify|fail|x'] * 2
            + ['2026-09-06T10:02:00Z|PR-REVIEW|pr-review|done|WARN'] * 3
            + ['2026-09-06T10:03:00Z|PR-REVIEW|pr-reconcile|done|cycle#1'] * 4
        )
        self.assertEqual(resolve_loop_counters(lines), {
            'RECONCILE_CYCLE': 1, 'VERIFY_ATTEMPTS': 2,
            'ITERATION': 3, 'PR_FEEDBACK_CYCLE': 4,
        })


class TestRunGateCheck(unittest.TestCase):
    """STEP_2_5/STEP_3's synchronous bash gate (task 10.1.9)."""

    def test_a_missing_lib_dir_fails_closed_to_structural_failure(self):
        with tempfile.TemporaryDirectory() as empty_lib:
            with tempfile.TemporaryDirectory() as tmp:
                log_file = Path(tmp) / 'CRE-1-pipeline.log'
                log_file.write_text('')
                code = run_gate_check('CRE-1', str(log_file), lib_dir=empty_lib)
        self.assertEqual(code, 2)

    def test_a_real_script_runs_against_the_real_lib(self):
        # A nonexistent ticket has no notes.md, no complexity, no Linear
        # context to auto-approve against — what is under test is that the
        # real script was reached and its own exit code came back, one of
        # the table's three defined codes, not that it approved anything.
        with tempfile.TemporaryDirectory() as tmp:
            log_file = Path(tmp) / 'CRE-NONEXISTENT-pipeline.log'
            log_file.write_text('')
            hb_log_file = Path(tmp) / 'CRE-NONEXISTENT-heartbeat.log'
            hb_log_file.write_text('')
            code = run_gate_check(
                'CRE-NONEXISTENT', str(log_file), str(hb_log_file),
                lib_dir=TICKET_AUTO_LIB, timeout=30)
        self.assertIn(code, (0, 1, 2))


if __name__ == '__main__':
    unittest.main()
