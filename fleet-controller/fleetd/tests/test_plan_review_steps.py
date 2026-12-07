"""Plan review (STEP_2_2) under phase dispatch: the script calls and the
routing (phase-dispatch-complete, design D8).

`router_step.plan_review_prepare|done|revise` run the real
`ticket-auto-pipeline/lib/plan-review.sh` over a scratch tickets root and
read its own output; `phase_dispatch.route_plan_review` maps the script's
answer to the next step. The reviewer's result file is written by the test,
the way the review agent writes it. No worker is forked and no model runs.
"""

import copy
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
PIPELINE = REPO_ROOT / 'ticket-auto-pipeline'
LIB = PIPELINE / 'lib'
TABLE_PATH = PIPELINE / 'skills' / 'ticket-flow' / 'dispatch-table.json'
REFERENCE = (PIPELINE / 'skills' / 'ticket-auto' / 'references'
             / 'plan-review.md')
TID = 'TST-1'
_TS = '2026-11-20T10:00:00Z'

_RESULTS = {
    'pass': 'None.\n',
    'block': ('### F1 — blocker — migration missing\n**Cites:** tasks.md\n'
              '**Problem:** p\n**Recommendation:** r\n'),
    'warn': ('### F1 — major — no retry on timeout\n**Cites:** design.md\n'
             '**Problem:** p\n**Recommendation:** r\n'),
}


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class Workspace:
    """A scratch tickets root with one ticket, its plan and its log."""

    def __init__(self, root, complexity='complex'):
        self.root = Path(root).resolve()
        self.ticket_dir = self.root / f'{TID}--thing'
        for sub in ('logs', 'home', 'repos/app'):
            (self.root / sub).mkdir(parents=True)
        self.ticket_dir.mkdir()
        scratch = self.root / 'scratch'
        scratch.mkdir()
        scratch.chmod(stat.S_IRWXU)
        self.log = self.root / 'logs' / f'{TID}-pipeline.log'
        self.log.write_text(f'{_TS}|META|schema|info|1\n')
        (self.ticket_dir / 'context.md').write_text('# TST-1\n\nDo it.\n')
        (self.ticket_dir / 'notes.md').write_text(
            '# Notes\n\n## Complexity\n\n'
            f'**Score:** {complexity}\n**Weighted:** 3\n'
            '**Axes:** multi-service\n**Reason:** two services\n')
        if complexity == 'complex':
            change = self.root / 'openspec' / 'changes' / 'tst-1-thing'
            (change / 'specs').mkdir(parents=True)
            (change / 'tasks.md').write_text('- [ ] 1.1 do it\n')
            (change / 'design.md').write_text('# Design\n')
        else:
            (self.ticket_dir / 'simple-fix.md').write_text('# Simple fix\n')
        ctx = {'tid': TID, 'LOG_FILE': str(self.log), 'HB_LOG_FILE': '',
               'REPOS_ROOT': str(self.root / 'repos')}
        # Named values only, as the supervisor builds it for an item.
        self.env = orchestration.build_item_env(ctx, environ={
            'PATH': os.environ.get('PATH', os.defpath),
            'HOME': str(self.root / 'home'),
            'TICKET_TMP_DIR': str(scratch),
            'CLAUDE_SKILLS_LIB': str(LIB),
        })

    def add(self, *bodies):
        with open(self.log, 'a') as fh:
            for body in bodies:
                fh.write(f'{_TS}|{body}\n')

    def exec_done(self):
        self.add('META|plan-review|info|router',
                 'EXEC|create-artifact|done|openspec', 'EXEC|exec|done|ok')

    def result(self, kind):
        (self.ticket_dir / 'plan-review.md').write_text(
            f'# Plan Review\n\n**Ticket:** {TID}\n\n## Findings\n\n'
            f'{_RESULTS[kind]}\n## Files Read\n\n- tasks.md\n')

    def lines(self):
        return self.log.read_text().splitlines()

    def has(self, fragment):
        return any(fragment in line for line in self.lines())

    def prepare(self):
        return router_step.plan_review_prepare(
            TID, str(self.log), self.env,
            repos_root=str(self.root / 'repos'), lib_dir=LIB)

    def done(self, text='PLAN_REVIEW written'):
        return router_step.plan_review_done(
            TID, str(self.log), text, self.env, lib_dir=LIB)

    def revise(self):
        return router_step.plan_review_revise(
            TID, str(self.log), self.env, lib_dir=LIB)

    def review(self, kind):
        prepared = self.prepare()
        if kind:
            self.result(kind)
        return prepared, self.done()


class _WsCase(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)

    def ws(self, complexity='complex'):
        return Workspace(tempfile.mkdtemp(dir=self._tmp.name), complexity)


class ScriptCallsTest(_WsCase):
    """The five outcomes, from the real script over fixture logs."""

    def test_pass_advances_and_the_script_writes_the_records(self):
        ws = self.ws()
        ws.exec_done()
        prepared, done = ws.review('pass')
        self.assertTrue(prepared.ok, prepared.detail)
        self.assertEqual((prepared.ready, prepared.round),
                         (router_step.PLAN_REVIEW_SPAWN, 1))
        # Where the manual router's ./logs default lands, as a full path.
        self.assertEqual(
            prepared.instructions_file,
            str(ws.root / 'logs' / f'{TID}-plan-review-instructions.txt'))
        text = router_step.read_instructions(prepared.instructions_file)
        self.assertIn(f'Ticket: {TID}. Review round: 1.', text)
        self.assertIn(str(ws.ticket_dir / 'plan-review.md'), text)
        self.assertTrue(done.ok, done.detail)
        self.assertEqual((done.verdict, done.decision, done.round),
                         ('PASS', 'advance', 1))
        self.assertTrue(ws.has('|EXEC|adversarial-review|done|PASS'))
        self.assertTrue(ws.has('|EXEC|plan-review|done|PASS round#1'))
        # The reviewer's return was captured through --return-file.
        capture = ws.root / 'logs' / f'{TID}-exec-agent.log'
        self.assertIn('PLAN_REVIEW written', capture.read_text())

    def test_skip_for_a_simple_ticket(self):
        ws = self.ws('simple')
        ws.exec_done()
        prepared = ws.prepare()
        self.assertTrue(prepared.ok, prepared.detail)
        self.assertEqual(prepared.ready, router_step.PLAN_REVIEW_SKIP)
        self.assertEqual(prepared.instructions_file, '')
        self.assertTrue(ws.has('|EXEC|plan-review|skip|complexity=simple'))

    def test_retry_then_revise_instructions(self):
        ws = self.ws()
        ws.exec_done()
        _prepared, done = ws.review('block')
        self.assertEqual((done.verdict, done.decision, done.blockers),
                         ('BLOCKED', 'retry', 1))
        self.assertFalse(ws.has('|META|gate-stop|fail|'))
        revise = ws.revise()
        self.assertTrue(revise.ok, revise.detail)
        self.assertEqual(revise.round, 1)
        self.assertEqual(
            revise.instructions_file,
            str(ws.root / 'logs' / f'{TID}-plan-revise-instructions.txt'))
        text = router_step.read_instructions(revise.instructions_file)
        self.assertIn('plan-review.md', text)
        self.assertIn('BLOCKED this plan', text)
        self.assertTrue(ws.has('|META|plan-revise|info|round#1'))

    def test_exhausted_at_the_tables_cap(self):
        cap = int(phase_mod.DispatchTable.load(TABLE_PATH).get(
            'STEP_2_2')['revise_loop']['max_iterations'])
        self.assertGreaterEqual(cap, 2)
        ws = self.ws()
        ws.exec_done()
        for round_no in range(1, cap):
            prepared, done = ws.review('block')
            self.assertEqual((prepared.round, done.decision),
                             (round_no, 'retry'))
            # The revised plan: EXEC ran again.
            ws.add('EXEC|exec|done|revised')
        self.assertFalse(ws.has('|META|gate-stop|fail|ADVERSARIAL_BLOCKED'))
        prepared, last = ws.review('block')
        self.assertEqual(prepared.round, cap)
        self.assertEqual((last.verdict, last.decision, last.round),
                         ('BLOCKED', 'exhausted', cap))
        self.assertTrue(ws.has('|META|gate-stop|fail|ADVERSARIAL_BLOCKED'))

    def test_invalid_when_the_reviewer_wrote_no_result(self):
        ws = self.ws()
        ws.exec_done()
        _prepared, done = ws.review('')
        self.assertTrue(done.ok, done.detail)
        self.assertEqual((done.verdict, done.decision), ('NONE', 'invalid'))
        self.assertTrue(
            ws.has('|META|gate-stop|fail|PLAN_REVIEW_NO_VERDICT'))

    def test_prepare_after_a_verdict_is_a_skip(self):
        ws = self.ws()
        ws.exec_done()
        ws.review('warn')
        self.assertEqual(ws.prepare().ready, router_step.PLAN_REVIEW_SKIP)


class ScriptFailureTest(_WsCase):
    """No answer from the script is `ok=False`, never a decision."""

    def _stub_lib(self, body):
        lib = Path(tempfile.mkdtemp(dir=self._tmp.name))
        script = lib / 'plan-review.sh'
        script.write_text('#!/usr/bin/env bash\n' + body)
        script.chmod(0o755)
        return lib

    def _log(self):
        logs = Path(tempfile.mkdtemp(dir=self._tmp.name)) / 'logs'
        logs.mkdir()
        log = logs / f'{TID}-pipeline.log'
        log.write_text('')
        return log

    def test_a_missing_script_is_unavailable(self):
        lib = Path(tempfile.mkdtemp(dir=self._tmp.name))
        log = self._log()
        for call in (
                lambda: router_step.plan_review_prepare(
                    TID, str(log), {}, lib_dir=lib),
                lambda: router_step.plan_review_done(
                    TID, str(log), '', {}, lib_dir=lib),
                lambda: router_step.plan_review_revise(
                    TID, str(log), {}, lib_dir=lib)):
            answer = call()
            self.assertFalse(answer.ok)
            self.assertTrue(answer.unavailable)
            self.assertIn('plan-review.sh not found', answer.detail)

    def test_a_non_zero_exit_gives_no_decision(self):
        lib = self._stub_lib('echo PLAN_REVIEW_DECISION=advance\nexit 3\n')
        done = router_step.plan_review_done(
            TID, str(self._log()), '', {'PATH': os.defpath}, lib_dir=lib)
        self.assertFalse(done.ok)
        self.assertFalse(done.unavailable)
        self.assertEqual(done.decision, '')
        self.assertIn('exited 3', done.detail)

    def test_an_unknown_decision_gives_no_decision(self):
        lib = self._stub_lib('echo PLAN_REVIEW_DECISION=approve\n')
        done = router_step.plan_review_done(
            TID, str(self._log()), '', {'PATH': os.defpath}, lib_dir=lib)
        self.assertFalse(done.ok)
        self.assertEqual(done.decision, '')

    def test_spawn_with_no_instructions_file_is_not_ready(self):
        lib = self._stub_lib('echo PLAN_REVIEW_READY=spawn\n')
        prepared = router_step.plan_review_prepare(
            TID, str(self._log()), {'PATH': os.defpath}, lib_dir=lib)
        self.assertFalse(prepared.ok)
        self.assertEqual(prepared.ready, '')

    def test_a_timeout_gives_no_decision(self):
        lib = self._stub_lib('sleep 30\n')
        done = router_step.plan_review_done(
            TID, str(self._log()), '', {'PATH': os.defpath}, lib_dir=lib,
            timeout=1)
        self.assertFalse(done.ok)
        self.assertIn('timed out', done.detail)

    def test_the_script_gets_the_given_environment_only(self):
        lib = self._stub_lib(
            'echo "PLAN_REVIEW_READY=skip"\n'
            'env > "$(dirname "$4")/env.txt"\n')
        log = self._log()
        os.environ['PRV_TEST_CANARY'] = 'leak'
        self.addCleanup(os.environ.pop, 'PRV_TEST_CANARY', None)
        prepared = router_step.plan_review_prepare(
            TID, str(log), {'PATH': os.defpath, 'REPOS_ROOT': '/x'},
            lib_dir=lib)
        self.assertTrue(prepared.ok, prepared.detail)
        seen = (log.parent / 'env.txt').read_text()
        self.assertNotIn('PRV_TEST_CANARY', seen)
        self.assertIn('REPOS_ROOT=/x', seen)
        self.assertIn('TICKET_RUN_TRIGGER=fleetd', seen)


class RouteTest(unittest.TestCase):
    """`route_plan_review`: the script's answer to the next step."""

    def test_the_four_decisions_and_the_skip(self):
        route = phase_mod.route_plan_review
        for decision in ('skip', 'advance'):
            r = route(decision)
            self.assertEqual((r.kind, r.step_id),
                             (phase_mod.NEXT_ADVANCE, 'STEP_2_5'))
        r = route('retry')
        self.assertEqual((r.kind, r.step_id, r.detail),
                         (phase_mod.NEXT_ADVANCE, 'STEP_2',
                          phase_mod.PLAN_REVISE_DETAIL))
        r = route('exhausted')
        self.assertEqual(
            (r.kind, r.exit_code, r.gate_stop_code, r.already_logged),
            (phase_mod.NEXT_TERMINAL, 1, 'ADVERSARIAL_BLOCKED', True))
        r = route('invalid')
        self.assertEqual(
            (r.kind, r.exit_code, r.gate_stop_code, r.already_logged),
            (phase_mod.NEXT_TERMINAL, 1, 'PLAN_REVIEW_NO_VERDICT', True))

    def test_no_answer_never_reaches_the_gate(self):
        for decision in ('', 'approve', None, 'PASS'):
            r = phase_mod.route_plan_review(decision)
            self.assertEqual(r.kind, phase_mod.NEXT_TERMINAL)
            self.assertEqual(r.exit_code, 1)
            self.assertEqual(r.gate_stop_code, 'PLAN_REVIEW_NO_VERDICT')
            # fleetd writes this stop itself: the script did not.
            self.assertFalse(r.already_logged)

    def test_the_blocked_code_is_the_table_s(self):
        table = phase_mod.DispatchTable.load(TABLE_PATH)
        self.assertEqual(
            table.get('STEP_2_2')['revise_loop']['gate_stop_code'],
            phase_mod.GATE_STOP_PLAN_REVIEW_BLOCKED)

    def test_next_step_routes_a_dispatched_step_2_2(self):
        data = copy.deepcopy(json.loads(TABLE_PATH.read_text()))
        for step in data['steps']:
            if step['step_id'] == 'STEP_2_2':
                step.pop('phase_dispatch', None)
        table = phase_mod.DispatchTable(data, source='test')
        r = phase_mod.next_step(table, 'STEP_2_2', None, {},
                                plan_review_decision='retry')
        self.assertEqual((r.kind, r.step_id),
                         (phase_mod.NEXT_ADVANCE, 'STEP_2'))
        r = phase_mod.next_step(table, 'STEP_2_2', None, {})
        self.assertEqual(r.kind, phase_mod.NEXT_TERMINAL)


class ReferenceParityTest(unittest.TestCase):
    """The manual router's procedure names what fleetd calls and routes on."""

    def test_the_reference_names_the_same_calls_and_decisions(self):
        text = REFERENCE.read_text()
        for needle in ('plan-review.sh prepare', 'plan-review.sh done',
                       'plan-review.sh revise', 'PLAN_REVIEW_READY',
                       'PLAN_REVIEW_DECISION',
                       'PLAN_REVISE_INSTRUCTIONS_FILE',
                       phase_mod.PLAN_REVISE_FROM_STEP):
            self.assertIn(needle, text)
        for decision in router_step.PLAN_REVIEW_DECISIONS:
            self.assertRegex(text, rf'\b{decision}\b')


if __name__ == '__main__':
    unittest.main()
