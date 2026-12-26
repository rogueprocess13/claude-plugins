"""
Tests for fleetd's gate-hold reconciliation (fleetd/gate_hold.py).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_gate_hold.py -v

The three things worth guarding, all of them found by building D14 rather
than by reading it:

- A poll that finds no approval must change nothing AND write nothing. The
  entry gate logs a held line every time it holds; on its own cadence against
  a ticket waiting three days that is hundreds of identical lines in the file
  detect-resume.sh, the detectors and the OTel exporter all read.
- The `RECONCILE_CYCLE` cap counts hold/re-approve cycles, not polls. Counting
  polls would gate-stop every ticket held over a weekend.
- A gate that could not run is not a gate that held. Collapsing the two would
  strand a ticket in a hold no re-check could ever clear.

The gate itself is never invoked here; it is injected. What is under test is
the decision made from its exit code, not Linear.
"""

import contextlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import gate_hold  # noqa: E402
from fleetd.phase_dispatch import DispatchTable  # noqa: E402

from fleetd.tests import _hermetic  # noqa: E402


def setUpModule():
    # GitHub #648: never run the installed ~/.claude/skills copy of flow.sh
    # or its libs, and never write under the real home.
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TICKET_AUTO_LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
TABLE_PATH = (
    REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
    / 'dispatch-table.json'
)

HELD_LINE = '2026-09-03T10:00:00Z|GATE|gate|fail|held: complex ticket'
PASS_LINE = '2026-09-03T10:00:00Z|GATE|gate|done|auto-approved'
STOP_LINE = '2026-09-03T10:00:00Z|META|gate-stop|fail|EXEC_NO_ARTIFACT'
FETCH_FAILED_HELD_LINE = (
    '2026-09-03T10:00:00Z|GATE|gate|fail|held: linear fetch failed '
    '(attempt 1/3) — get_issue(CRE-9) failed')
GATE_HELD_MARKER = '2026-09-03T09:30:00Z|META|gate-held|info|held'


def _gate(exit_code, lines):
    """A stand-in entry gate returning a fixed answer."""
    def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
        return exit_code, list(lines)
    return probe


class GateHoldTestBase(unittest.TestCase):
    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)
        self.tmp = tempfile.mkdtemp()
        self.log = Path(self.tmp) / 'CRE-9-pipeline.log'
        self.log.write_text('2026-09-03T09:00:00Z|META|schema|info|1\n')

    def _reconcile(self, exit_code, lines, **row):
        # A held ticket's row always carries a real hold_kind (set_hold
        # requires one); default to 'gate' here so every pre-existing test
        # below keeps exercising the 'gate' release predicate unchanged.
        row.setdefault('hold_kind', 'gate')
        return gate_hold.reconcile_hold(
            self.table, 'CRE-9', row, str(self.log),
            entry_gate=_gate(exit_code, lines))

    def _log_lines(self):
        return [ln for ln in self.log.read_text().splitlines() if ln.strip()]


class TestStillHeld(GateHoldTestBase):

    def test_a_still_held_ticket_stays_held(self):
        d = self._reconcile(gate_hold.GATE_ENTRY_HELD, [HELD_LINE],
                            reconcile_cycle=0, position='STEP_2_5')
        self.assertEqual(d.action, gate_hold.HOLD)

    def test_a_still_held_poll_does_not_advance_the_cycle(self):
        """Polls are not cycles. Counting them gate-stops a weekend wait."""
        d = self._reconcile(gate_hold.GATE_ENTRY_HELD, [HELD_LINE],
                            reconcile_cycle=1, position='STEP_2_5')
        self.assertEqual(d.cycle, 1)

    def test_a_still_held_poll_writes_nothing_to_the_pipeline_log(self):
        before = self._log_lines()
        self._reconcile(gate_hold.GATE_ENTRY_HELD, [HELD_LINE],
                        reconcile_cycle=0)
        self.assertEqual(self._log_lines(), before)

    def test_many_polls_leave_the_log_untouched(self):
        before = self._log_lines()
        for _ in range(50):
            self._reconcile(gate_hold.GATE_ENTRY_HELD, [HELD_LINE],
                            reconcile_cycle=0)
        self.assertEqual(self._log_lines(), before)


class TestGateFetchFailureHold(GateHoldTestBase):
    """tracker-read-failure-policy section 6: a still-held gate whose
    reason is 'linear fetch failed' must not stay silent forever the way
    every other held reason correctly does — gate-check.sh's own bash-side
    attempt cap cannot see across separate reconcile probes (each runs
    against a fresh scratch log), so this reconciler-side cap is what
    actually bounds a persistent tracker outage.
    """

    def _append_gate_held_marker(self):
        with open(self.log, 'a') as fh:
            fh.write(GATE_HELD_MARKER + '\n')

    def test_first_fetch_failure_probe_holds_and_logs_attempt_one(self):
        self._append_gate_held_marker()
        d = self._reconcile(gate_hold.GATE_ENTRY_HELD,
                            [FETCH_FAILED_HELD_LINE], reconcile_cycle=0)
        self.assertEqual(d.action, gate_hold.HOLD)
        lines = self._log_lines()
        self.assertTrue(
            any('gate-fetch-probe|fail|attempt=1/3' in ln for ln in lines),
            lines)

    def test_non_fetch_failure_held_reason_still_writes_nothing(self):
        """The pre-existing silent-poll guarantee (complex ticket, manual
        mode, ...) is unaffected — only the fetch-failure reason counts."""
        self._append_gate_held_marker()
        before = self._log_lines()
        self._reconcile(gate_hold.GATE_ENTRY_HELD, [HELD_LINE],
                        reconcile_cycle=0)
        self.assertEqual(self._log_lines(), before)

    def test_third_consecutive_fetch_failure_probe_gate_stops(self):
        self._append_gate_held_marker()
        d1 = self._reconcile(gate_hold.GATE_ENTRY_HELD,
                             [FETCH_FAILED_HELD_LINE], reconcile_cycle=0)
        d2 = self._reconcile(gate_hold.GATE_ENTRY_HELD,
                             [FETCH_FAILED_HELD_LINE], reconcile_cycle=0)
        d3 = self._reconcile(gate_hold.GATE_ENTRY_HELD,
                             [FETCH_FAILED_HELD_LINE], reconcile_cycle=0)
        self.assertEqual(d1.action, gate_hold.HOLD)
        self.assertEqual(d2.action, gate_hold.HOLD)
        self.assertEqual(d3.action, gate_hold.GATE_STOP)
        self.assertEqual(d3.gate_stop_code, 'LINEAR_FETCH_FAILED')
        lines = self._log_lines()
        self.assertTrue(
            any('META|gate-stop|fail|LINEAR_FETCH_FAILED' in ln
                for ln in lines),
            lines)

    def test_attempt_count_is_scoped_to_the_current_hold(self):
        """Probe attempts from a prior, already-released hold must not
        bleed into a new hold's count — otherwise a ticket that resolves
        one outage and later hits a fresh one would gate-stop immediately."""
        self._append_gate_held_marker()
        self._reconcile(gate_hold.GATE_ENTRY_HELD, [FETCH_FAILED_HELD_LINE],
                        reconcile_cycle=0)
        self._reconcile(gate_hold.GATE_ENTRY_HELD, [FETCH_FAILED_HELD_LINE],
                        reconcile_cycle=0)
        # Simulate release + a brand new hold episode starting.
        with open(self.log, 'a') as fh:
            fh.write(
                '2026-09-03T11:00:00Z|GATE|gate|done|auto-approved\n')
        self._append_gate_held_marker()

        d = self._reconcile(gate_hold.GATE_ENTRY_HELD,
                            [FETCH_FAILED_HELD_LINE], reconcile_cycle=0)
        self.assertEqual(d.action, gate_hold.HOLD)
        lines = self._log_lines()
        self.assertTrue(
            any('gate-fetch-probe|fail|attempt=1/3' in ln for ln in lines),
            lines)

    def test_max_attempts_env_override(self):
        self._append_gate_held_marker()
        os.environ['FLEET_GATE_FETCH_MAX_ATTEMPTS'] = '1'
        try:
            d = self._reconcile(gate_hold.GATE_ENTRY_HELD,
                                [FETCH_FAILED_HELD_LINE], reconcile_cycle=0)
        finally:
            del os.environ['FLEET_GATE_FETCH_MAX_ATTEMPTS']
        self.assertEqual(d.action, gate_hold.GATE_STOP)


class TestGateFetchFailureHoldPhaseDispatch(GateHoldTestBase):
    """Under phase dispatch no `META|gate-held` marker is written (only the
    router's SKILL.md writes one), so the count starts at the store hold
    row's own `held_at`, which fleetd writes. Before this fix the count was
    always 0 there and `FLEET_GATE_FETCH_MAX_ATTEMPTS` was never reached.
    """

    HELD_AT = '2026-09-03T10:00:00Z'

    def _probe(self, **row):
        row.setdefault('held_at', self.HELD_AT)
        return self._reconcile(gate_hold.GATE_ENTRY_HELD,
                               [FETCH_FAILED_HELD_LINE], reconcile_cycle=0,
                               **row)

    def test_third_probe_gate_stops_without_a_gate_held_marker(self):
        d1, d2, d3 = self._probe(), self._probe(), self._probe()
        self.assertEqual([d1.action, d2.action],
                         [gate_hold.HOLD, gate_hold.HOLD])
        self.assertEqual(d3.action, gate_hold.GATE_STOP)
        self.assertEqual(d3.gate_stop_code, 'LINEAR_FETCH_FAILED')
        lines = self._log_lines()
        self.assertTrue(any('gate-fetch-probe|fail|attempt=2/3' in ln
                            for ln in lines), lines)

    def test_probe_lines_from_before_the_hold_do_not_count(self):
        with open(self.log, 'a') as fh:
            for _ in range(5):
                fh.write('2026-09-03T09:59:59Z|META|gate-fetch-probe|fail|'
                         'attempt=1/3\n')
        d = self._probe()
        self.assertEqual(d.action, gate_hold.HOLD)
        self.assertTrue(any('gate-fetch-probe|fail|attempt=1/3' in ln
                            for ln in self._log_lines()[-1:]))

    def test_a_worker_written_marker_does_not_reset_the_count(self):
        self._probe()
        self._probe()
        with open(self.log, 'a') as fh:
            fh.write(GATE_HELD_MARKER + '\n')
        self.assertEqual(self._probe().action, gate_hold.GATE_STOP)

    def test_router_path_with_marker_and_held_at_counts_the_same(self):
        with open(self.log, 'a') as fh:
            fh.write(GATE_HELD_MARKER + '\n')
        actions = [self._probe().action for _ in range(3)]
        self.assertEqual(actions, [gate_hold.HOLD, gate_hold.HOLD,
                                   gate_hold.GATE_STOP])

    def test_future_stamped_probe_lines_do_not_count(self):
        with open(self.log, 'a') as fh:
            for _ in range(5):
                fh.write('2999-01-01T00:00:00Z|META|gate-fetch-probe|fail|'
                         'attempt=1/3\n')
        self.assertEqual(self._probe().action, gate_hold.HOLD)


class TestGateFetchFailureHoldFleetdCount(GateHoldTestBase):
    """The fetch-attempt count is fleetd's own (`fetch_probes`, the file
    of kind `gate-fetch-probes`), not the probe lines of the pipeline log,
    which a worker can write. Same number of probes before the stop."""

    HELD_AT = '2026-09-03T10:00:00Z'

    def setUp(self):
        super().setUp()
        self.counts = Path(self.tmp) / 'fleetd-gate-fetch-probes.json'

    def _probe(self, hold_id='hold:CRE-9:g0:a1'):
        return gate_hold.reconcile_hold(
            self.table, 'CRE-9',
            {'hold_kind': 'gate', 'hold_id': hold_id,
             'held_at': self.HELD_AT}, str(self.log),
            entry_gate=_gate(gate_hold.GATE_ENTRY_HELD,
                             [FETCH_FAILED_HELD_LINE]),
            fetch_probes=str(self.counts))

    def _drop_probe_lines(self):
        self.log.write_text(''.join(
            ln + '\n' for ln in self._log_lines()
            if '|gate-fetch-probe|' not in ln))

    def test_a_worker_that_removes_the_probe_lines_does_not_reset_it(self):
        self.assertEqual(self._probe().action, gate_hold.HOLD)
        self.assertEqual(self._probe().action, gate_hold.HOLD)
        self._drop_probe_lines()
        d = self._probe()
        self.assertEqual((d.action, d.gate_stop_code),
                         (gate_hold.GATE_STOP, 'LINEAR_FETCH_FAILED'))
        self.assertTrue(any('META|gate-stop|fail|LINEAR_FETCH_FAILED' in ln
                            for ln in self._log_lines()))

    def test_a_new_hold_begins_again(self):
        self._probe()
        self._probe()
        self.assertEqual(self._probe('hold:CRE-9:g0:a2').action,
                         gate_hold.HOLD)
        self.assertEqual(json.loads(self.counts.read_text()),
                         {'CRE-9': ['hold:CRE-9:g0:a2', 1]})

    def test_a_broken_file_is_said_and_written_fresh(self):
        for text in ('not json', '[]', '{"x": "' + 'y' * (1 << 20) + '"}'):
            with self.subTest(text=text[:12]):
                self.counts.write_text(text)
                err = io.StringIO()
                with contextlib.redirect_stderr(err):
                    self.assertEqual(gate_hold.note_fetch_probe(
                        str(self.counts), 'CRE-9', 'h'), 1)
                self.assertIn('written fresh', err.getvalue())
                self.assertEqual(json.loads(self.counts.read_text()),
                                 {'CRE-9': ['h', 1]})
        # The log's lines are not counted after that: a worker that drops
        # them changes nothing.
        self._probe()
        self._probe()
        self._drop_probe_lines()
        self.assertEqual(self._probe().action, gate_hold.GATE_STOP)

    def test_a_file_that_cannot_be_used_counts_the_log(self):
        self.counts.mkdir()                      # not a regular file
        actions = [self._probe().action for _ in range(3)]
        self.assertEqual(actions, [gate_hold.HOLD, gate_hold.HOLD,
                                   gate_hold.GATE_STOP])

    def test_entries_of_tickets_with_no_hold_are_pruned(self):
        gate_hold.note_fetch_probe(str(self.counts), 'A-1', 'h1')
        gate_hold.note_fetch_probe(str(self.counts), 'B-2', 'h2')
        gate_hold.prune_fetch_probes(str(self.counts), {'B-2'})
        self.assertEqual(json.loads(self.counts.read_text()),
                         {'B-2': ['h2', 1]})
        gate_hold.prune_fetch_probes(str(self.counts / 'none'), set())

    def test_note_fetch_probe(self):
        self.assertIsNone(gate_hold.note_fetch_probe(None, 'T', 'h'))
        self.assertIsNone(gate_hold.note_fetch_probe(str(self.counts),
                                                     'T', ''))
        self.assertEqual([gate_hold.note_fetch_probe(str(self.counts),
                                                     'T', 'h')
                          for _ in range(2)], [1, 2])


class TestRelease(GateHoldTestBase):

    def test_a_passing_gate_releases_the_hold(self):
        d = self._reconcile(gate_hold.GATE_ENTRY_PASS, [PASS_LINE],
                            reconcile_cycle=0, position='STEP_2_5')
        self.assertEqual(d.action, gate_hold.RELEASE)

    def test_release_advances_the_reconcile_cycle(self):
        d = self._reconcile(gate_hold.GATE_ENTRY_PASS, [PASS_LINE],
                            reconcile_cycle=1)
        self.assertEqual(d.cycle, 2)

    def test_release_carries_the_recorded_dispatch_position(self):
        """Resume is read, never reconstructed — fleetd did the dispatch."""
        d = self._reconcile(gate_hold.GATE_ENTRY_PASS, [PASS_LINE],
                            position='STEP_4_5')
        self.assertEqual(d.position, 'STEP_4_5')

    def test_release_appends_the_gate_s_own_lines(self):
        self._reconcile(gate_hold.GATE_ENTRY_PASS, [PASS_LINE])
        self.assertIn(PASS_LINE, self._log_lines())


class TestGateStop(GateHoldTestBase):

    def test_a_structural_gate_failure_stops(self):
        d = self._reconcile(gate_hold.GATE_ENTRY_STOP, [STOP_LINE])
        self.assertEqual(d.action, gate_hold.GATE_STOP)

    def test_a_structural_failure_keeps_the_gate_s_own_reason(self):
        self._reconcile(gate_hold.GATE_ENTRY_STOP, [STOP_LINE])
        self.assertIn(STOP_LINE, self._log_lines())

    def test_a_gate_stop_carries_the_gates_own_code(self):
        d = self._reconcile(gate_hold.GATE_ENTRY_STOP, [STOP_LINE])
        self.assertEqual(d.gate_stop_code, 'EXEC_NO_ARTIFACT')
        d = self._reconcile(gate_hold.GATE_ENTRY_STOP, [
            STOP_LINE,
            '2026-09-03T10:00:01Z|META|gate-stop|fail|APPROVAL_REVOKED — x'])
        self.assertEqual(d.gate_stop_code, 'APPROVAL_REVOKED')

    def test_a_gate_stop_with_no_readable_code_carries_none(self):
        for lines in ([], [PASS_LINE],
                      ['2026-09-03T10:00:00Z|META|gate-stop|fail|not a code'],
                      ['2026-09-03T10:00:00Z|META|gate-stop|fail|lower_case'],
                      ['2026-09-03T10:00:00Z|META|gate-stop|fail|'],
                      ['2026-09-03T10:00:00Z|META|gate-stop|warn|A_CODE']):
            with self.subTest(lines=lines):
                d = self._reconcile(gate_hold.GATE_ENTRY_STOP, lines)
                self.assertEqual(d.action, gate_hold.GATE_STOP)
                self.assertEqual(d.gate_stop_code, '')

    def test_the_cycle_cap_comes_from_the_table(self):
        cap = self.table.loop('STEP_3_5')['max_iterations']
        d = self._reconcile(gate_hold.GATE_ENTRY_PASS, [PASS_LINE],
                            reconcile_cycle=cap)
        self.assertEqual(d.action, gate_hold.GATE_STOP)
        self.assertEqual(d.gate_stop_code,
                         self.table.loop('STEP_3_5')['gate_stop_code'])

    def test_the_cap_is_checked_before_the_gate_is_even_probed(self):
        """An exhausted ticket must not cost a Linear round trip."""
        calls = []

        def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            calls.append(tid)
            return gate_hold.GATE_ENTRY_PASS, [PASS_LINE]

        cap = self.table.loop('STEP_3_5')['max_iterations']
        gate_hold.reconcile_hold(
            self.table, 'CRE-9',
            {'reconcile_cycle': cap, 'hold_kind': 'gate'}, str(self.log),
            entry_gate=probe)
        self.assertEqual(calls, [])

    def test_one_below_the_cap_still_releases(self):
        cap = self.table.loop('STEP_3_5')['max_iterations']
        d = self._reconcile(gate_hold.GATE_ENTRY_PASS, [PASS_LINE],
                            reconcile_cycle=cap - 1)
        self.assertEqual(d.action, gate_hold.RELEASE)


class TestUnanswerableProbe(GateHoldTestBase):

    def test_a_timeout_is_unavailable_not_held(self):
        """A gate that could not run is a different fact from one that held
        — UNAVAILABLE is never collapsed into HOLD (design.md D7)."""
        d = self._reconcile(None, [])
        self.assertEqual(d.action, gate_hold.UNAVAILABLE)
        self.assertIn('did not answer', d.detail)

    def test_an_undocumented_exit_code_is_unavailable_not_held(self):
        d = self._reconcile(127, [])
        self.assertEqual(d.action, gate_hold.UNAVAILABLE)
        self.assertIn('did not answer', d.detail)
        self.assertNotEqual(d.detail, 'still held')

    def test_an_unanswerable_probe_writes_nothing(self):
        before = self._log_lines()
        self._reconcile(127, [STOP_LINE])
        self.assertEqual(self._log_lines(), before)


class TestUnregisteredHoldKind(GateHoldTestBase):
    """'external' is a placeholder for a future hold kind (design.md
    Non-Goals: "external/deploy hold kinds") with no registered predicate.
    It must resolve to UNAVAILABLE — never a release (a premise nothing
    evaluated) and never a gate-stop (killing a ticket over a missing
    feature). 'human' used to be the example here; human-hold-protocol
    registered its own predicate below, so this class now uses a kind that
    genuinely has none."""

    def test_unregistered_kind_yields_unavailable(self):
        calls = []

        def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            calls.append(tid)
            return gate_hold.GATE_ENTRY_PASS, [PASS_LINE]

        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9', {'hold_kind': 'external'}, str(self.log),
            entry_gate=probe)
        self.assertEqual(d.action, gate_hold.UNAVAILABLE)
        # No predicate is registered for 'external' — the gate probe (which
        # would only be meaningful for 'gate') must never be invoked.
        self.assertEqual(calls, [])

    def test_unregistered_kind_leaves_the_row_untouched(self):
        before = self._log_lines()
        gate_hold.reconcile_hold(
            self.table, 'CRE-9', {'hold_kind': 'external'}, str(self.log))
        self.assertEqual(self._log_lines(), before)

    def test_an_empty_hold_kind_is_also_unavailable(self):
        """A row with no hold_kind at all (should not occur once set_hold
        always writes one, but the dispatch must not guess) is unavailable,
        not silently treated as 'gate'."""
        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9', {}, str(self.log))
        self.assertEqual(d.action, gate_hold.UNAVAILABLE)


HOLD_ID = 'hold:CRE-9:g1:a1'


class HumanHoldTestBase(unittest.TestCase):
    """Base for the 'human' release predicate — mirrors GateHoldTestBase,
    but the probe under test is `probe_human_answer` (Linear comments), not
    a bash gate, so tests inject `answer_probe` instead of `entry_gate`."""

    def setUp(self):
        self.table = DispatchTable.load(TABLE_PATH)
        self.tmp = tempfile.mkdtemp()
        self.log = Path(self.tmp) / 'CRE-9-pipeline.log'
        self.log.write_text('2026-09-06T09:00:00Z|META|schema|info|1\n')

    def _reconcile(self, action, detail='', **row):
        row.setdefault('hold_kind', 'human')
        row.setdefault('hold_id', HOLD_ID)
        row.setdefault('held_at', '2026-09-06T09:00:00Z')

        def probe(tid, hold_id, held_at, lib_dir=None):
            return action, detail

        return gate_hold.reconcile_hold(
            self.table, 'CRE-9', row, str(self.log),
            answer_probe=probe)


class TestHumanHoldAnswered(HumanHoldTestBase):

    def test_answered_releases_the_hold(self):
        d = self._reconcile(gate_hold.ANSWERED, 'answered by U1',
                            reconcile_cycle=0, position='STEP_2')
        self.assertEqual(d.action, gate_hold.RELEASE)

    def test_answered_advances_the_reconcile_cycle(self):
        d = self._reconcile(gate_hold.ANSWERED, reconcile_cycle=1)
        self.assertEqual(d.cycle, 2)

    def test_answered_carries_the_recorded_dispatch_position(self):
        """Resume is read, never reconstructed — the position never comes
        from the hold record (human-hold-release spec)."""
        d = self._reconcile(gate_hold.ANSWERED, position='STEP_4_5')
        self.assertEqual(d.position, 'STEP_4_5')

    def test_answered_carries_hold_id_and_generation(self):
        d = self._reconcile(gate_hold.ANSWERED, hold_id=HOLD_ID,
                            hold_generation=3)
        self.assertEqual(d.hold_id, HOLD_ID)
        self.assertEqual(d.hold_generation, 3)


class TestHumanHoldNotAnswered(HumanHoldTestBase):

    def test_not_answered_stays_held(self):
        d = self._reconcile(gate_hold.NOT_ANSWERED, 'no qualifying comment')
        self.assertEqual(d.action, gate_hold.HOLD)

    def test_not_answered_does_not_advance_the_cycle(self):
        d = self._reconcile(gate_hold.NOT_ANSWERED, reconcile_cycle=1)
        self.assertEqual(d.cycle, 1)

    def test_a_bot_authored_comment_does_not_release(self):
        """The non-bot condition is load-bearing (design.md D3) — modelled
        here at the probe boundary, since probe_human_answer itself owns
        the bot-identity check; the reconcile layer must simply respect
        whatever the probe decides."""
        d = self._reconcile(gate_hold.NOT_ANSWERED,
                            'bot-authored comment ignored')
        self.assertEqual(d.action, gate_hold.HOLD)


class TestHumanHoldUnavailable(HumanHoldTestBase):

    def test_api_failure_is_unavailable_never_not_answered(self):
        d = self._reconcile(gate_hold.UNAVAILABLE, 'get_me failed: timeout')
        self.assertEqual(d.action, gate_hold.UNAVAILABLE)

    def test_unavailable_does_not_advance_the_cycle(self):
        d = self._reconcile(gate_hold.UNAVAILABLE, reconcile_cycle=2)
        self.assertEqual(d.cycle, 2)

    def test_unavailable_writes_nothing_to_the_pipeline_log(self):
        before = self.log.read_text()
        self._reconcile(gate_hold.UNAVAILABLE)
        self.assertEqual(self.log.read_text(), before)


class TestHumanHoldFenceGuard(HumanHoldTestBase):
    """A hold created against a since-fenced generation is not released
    into it (human-hold-release spec, mirrors flow.sh's fence guard)."""

    def test_hold_generation_at_fence_is_refused(self):
        d = self._reconcile(gate_hold.ANSWERED, hold_generation=2,
                            fenced_generation=2)
        self.assertEqual(d.action, gate_hold.HOLD)
        self.assertIn('refused', d.detail)

    def test_hold_generation_below_fence_is_refused(self):
        d = self._reconcile(gate_hold.ANSWERED, hold_generation=1,
                            fenced_generation=3)
        self.assertEqual(d.action, gate_hold.HOLD)

    def test_hold_generation_above_fence_releases_normally(self):
        d = self._reconcile(gate_hold.ANSWERED, hold_generation=5,
                            fenced_generation=2)
        self.assertEqual(d.action, gate_hold.RELEASE)

    def test_fenced_generation_none_never_refuses(self):
        """An unfenced ticket (the common case) is unaffected."""
        d = self._reconcile(gate_hold.ANSWERED, hold_generation=1,
                            fenced_generation=None)
        self.assertEqual(d.action, gate_hold.RELEASE)


class TestHumanHoldCycleCap(HumanHoldTestBase):

    def test_the_cycle_cap_comes_from_the_table(self):
        cap = self.table.loop('STEP_3_5')['max_iterations']
        d = self._reconcile(gate_hold.ANSWERED, reconcile_cycle=cap)
        self.assertEqual(d.action, gate_hold.GATE_STOP)
        self.assertEqual(d.gate_stop_code,
                         self.table.loop('STEP_3_5')['gate_stop_code'])

    def test_the_cap_is_checked_before_the_probe_even_runs(self):
        calls = []

        def probe(tid, hold_id, held_at, lib_dir=None):
            calls.append(tid)
            return gate_hold.ANSWERED, ''

        cap = self.table.loop('STEP_3_5')['max_iterations']
        gate_hold.reconcile_hold(
            self.table, 'CRE-9',
            {'reconcile_cycle': cap, 'hold_kind': 'human',
             'hold_id': HOLD_ID}, str(self.log), answer_probe=probe)
        self.assertEqual(calls, [])

    def test_one_below_the_cap_still_releases(self):
        cap = self.table.loop('STEP_3_5')['max_iterations']
        d = self._reconcile(gate_hold.ANSWERED, reconcile_cycle=cap - 1)
        self.assertEqual(d.action, gate_hold.RELEASE)


class TestProbeHumanAnswer(unittest.TestCase):
    """`probe_human_answer` itself — the Linear-reading half, with
    `subprocess.run` stubbed so no network call is ever made."""

    def setUp(self):
        self.lib_dir = (REPO_ROOT / 'ticket-auto-pipeline' / 'lib')
        self._real_run = gate_hold.subprocess.run

    def tearDown(self):
        gate_hold.subprocess.run = self._real_run

    def _stub(self, me_json, comments_json, me_rc=0, comments_rc=0):
        calls = []

        def fake_run(argv, **kwargs):
            calls.append(argv)
            script = argv[-1] if isinstance(argv, list) else str(argv)
            if 'get_me' in script:
                return _Proc(me_rc, me_json, '')
            return _Proc(comments_rc, comments_json, '')

        gate_hold.subprocess.run = fake_run
        return calls

    def test_answered_when_non_bot_comment_after_held_at_carries_token(self):
        self._stub(
            '{"id": "bot-1", "name": "Fleet Bot"}',
            '[{"id": "c1", "body": "quoting hold:CRE-9:g1:a1 here", '
            '"createdAt": "2026-09-06T10:00:00.000Z", '
            '"user": {"id": "human-1", "name": "A Human"}}]')
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.ANSWERED)

    def test_bot_authored_comment_does_not_release(self):
        self._stub(
            '{"id": "bot-1", "name": "Fleet Bot"}',
            '[{"id": "c1", "body": "quoting hold:CRE-9:g1:a1 here", '
            '"createdAt": "2026-09-06T10:00:00.000Z", '
            '"user": {"id": "bot-1", "name": "Fleet Bot"}}]')
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.NOT_ANSWERED)

    def test_a_comment_with_no_author_id_never_counts(self):
        for user in (None, {}, {'id': None}, {'id': ''}, {'id': 7}):
            for accept in (False, True):
                with self.subTest(user=user, accept=accept):
                    self._stub('{"id": "bot-1"}', json.dumps([{
                        'id': 'c1', 'body': f'{HOLD_ID} yes',
                        'createdAt': '2026-09-06T10:00:00.000Z',
                        'user': user}]))
                    action, detail = gate_hold.probe_human_answer(
                        'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z',
                        lib_dir=self.lib_dir, accept_key_owner=accept)
                    self.assertEqual(action, gate_hold.NOT_ANSWERED)
                    self.assertIn('no author id', detail)

    def test_an_authored_comment_beside_one_with_no_author_still_counts(self):
        self._stub('{"id": "bot-1"}', json.dumps([
            {'id': 'c1', 'body': f'{HOLD_ID} yes',
             'createdAt': '2026-09-06T10:00:00.000Z', 'user': None},
            {'id': 'c2', 'body': f'{HOLD_ID} yes',
             'createdAt': '2026-09-06T10:01:00.000Z',
             'user': {'id': 'human-1'}}]))
        action, detail = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.ANSWERED)
        self.assertIn('human-1', detail)

    def test_a_user_that_is_no_object_is_unavailable(self):
        for user in ('human-1', ['human-1'], 7, True):
            for accept in (False, True):
                with self.subTest(user=user, accept=accept):
                    self._stub('{"id": "bot-1"}', json.dumps([{
                        'id': 'c1', 'body': f'{HOLD_ID} yes',
                        'createdAt': '2026-09-06T10:00:00.000Z',
                        'user': user}]))
                    action, detail = gate_hold.probe_human_answer(
                        'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z',
                        lib_dir=self.lib_dir, accept_key_owner=accept)
                    self.assertEqual(action, gate_hold.UNAVAILABLE)
                    self.assertIn('user', detail)

    _OWNER_REPLY = (
        '[{"id": "c1", "body": "hold:CRE-9:g1:a1 1. yes", '
        '"createdAt": "2026-09-06T10:00:00.000Z", '
        '"user": {"id": "bot-1"}}]')

    def test_key_owner_reply_does_not_release_by_default(self):
        os.environ.pop('FLEET_HOLD_ACCEPT_KEY_OWNER', None)
        self._stub('{"id": "bot-1"}', self._OWNER_REPLY)
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.NOT_ANSWERED)

    def test_only_the_value_true_turns_the_setting_on(self):
        for value, want in (('true', True), ('1', False), ('True', False),
                            ('yes', False), ('', False), ('false', False)):
            with mock.patch.dict(os.environ,
                                 {'FLEET_HOLD_ACCEPT_KEY_OWNER': value}):
                self.assertIs(gate_hold.hold_accept_key_owner(), want, value)

    def test_key_owner_reply_releases_with_the_setting_on(self):
        self._stub('{"id": "bot-1"}', self._OWNER_REPLY)
        with mock.patch.dict(os.environ,
                             {'FLEET_HOLD_ACCEPT_KEY_OWNER': 'true'}):
            action, detail = gate_hold.probe_human_answer(
                'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z',
                lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.ANSWERED)
        self.assertIn('key owner', detail)
        self.assertIn('FLEET_HOLD_ACCEPT_KEY_OWNER', detail)

    def test_fleetds_own_request_never_releases_with_the_setting_on(self):
        """Every request fleetd posts quotes the hold id, after the hold
        began, with the same key."""
        for build in (
                lambda: '\n'.join([
                    f'{gate_hold.HOLD_REQUEST_PREFIX} — waiting on you** · '
                    f'`{HOLD_ID}`', '', 'Reply in a comment **quoting '
                    f'`{HOLD_ID}`** to release the pipeline.']),
                lambda: gate_hold.gate_hold_comment_body(
                    'CRE-9', HOLD_ID, 'complex')):
            body = build()
            self.assertIn(HOLD_ID, body)
            comments = json.dumps([{
                'id': 'c1', 'body': '\n  ' + body,
                'createdAt': '2026-09-06T10:00:00.000Z',
                'user': {'id': 'bot-1'}}])
            self._stub('{"id": "bot-1"}', comments)
            action, _ = gate_hold.probe_human_answer(
                'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z',
                lib_dir=self.lib_dir, accept_key_owner=True)
            self.assertEqual(action, gate_hold.NOT_ANSWERED, body[:40])

    def test_posted_request_opens_with_the_prefix(self):
        """The text `post_human_hold_comment` sends is what the probe
        skips: the two must not drift apart."""
        seen = {}

        def fake_run(argv, **kwargs):
            seen.setdefault('body', (kwargs.get('env') or {}).get('BODY'))
            return _Proc(0, '', '')

        gate_hold.subprocess.run = fake_run
        gate_hold.post_human_hold_comment(
            'CRE-9', HOLD_ID, 'IMPLEMENT', [('1', 'Which?')],
            lib_dir=self.lib_dir)
        self.assertTrue(seen['body'].startswith(gate_hold.HOLD_REQUEST_PREFIX))
        self.assertIn(HOLD_ID, seen['body'])

    def test_key_owner_reply_still_needs_the_hold_id_and_the_time(self):
        for body, at in (('1. yes', '2026-09-06T10:00:00.000Z'),
                         ('hold:CRE-9:g1:a1 yes', '2026-09-06T08:00:00.000Z')):
            self._stub('{"id": "bot-1"}', json.dumps([{
                'id': 'c1', 'body': body, 'createdAt': at,
                'user': {'id': 'bot-1'}}]))
            action, _ = gate_hold.probe_human_answer(
                'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z',
                lib_dir=self.lib_dir, accept_key_owner=True)
            self.assertEqual(action, gate_hold.NOT_ANSWERED, body)

    def test_comment_without_token_does_not_release(self):
        self._stub(
            '{"id": "bot-1"}',
            '[{"id": "c1", "body": "just chatting", '
            '"createdAt": "2026-09-06T10:00:00.000Z", '
            '"user": {"id": "human-1"}}]')
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.NOT_ANSWERED)

    def test_pre_hold_comment_does_not_release(self):
        self._stub(
            '{"id": "bot-1"}',
            '[{"id": "c1", "body": "quoting hold:CRE-9:g1:a1", '
            '"createdAt": "2026-09-06T08:00:00.000Z", '
            '"user": {"id": "human-1"}}]')
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.NOT_ANSWERED)

    def test_comment_quoting_a_superseded_hold_id_is_a_no_op(self):
        """Quoting a stale hold_id is checked against THIS hold's id, so an
        answer to a superseded hold does not match here — the caller passed
        the current hold_id, and a comment naming a different, prior one
        does not contain it."""
        self._stub(
            '{"id": "bot-1"}',
            '[{"id": "c1", "body": "quoting hold:CRE-9:g1:a1 (an old one)", '
            '"createdAt": "2026-09-06T10:00:00.000Z", '
            '"user": {"id": "human-1"}}]')
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', 'hold:CRE-9:g1:a2', '2026-09-06T09:00:00Z',
            lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.NOT_ANSWERED)

    def test_get_me_failure_is_unavailable(self):
        self._stub('', '[]', me_rc=1)
        action, detail = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.UNAVAILABLE)
        self.assertIn('get_me', detail)

    def test_get_comments_failure_is_unavailable(self):
        self._stub('{"id": "bot-1"}', '', comments_rc=1)
        action, detail = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.UNAVAILABLE)

    def test_unparseable_response_is_unavailable_not_not_answered(self):
        self._stub('not json', '[]')
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.UNAVAILABLE)

    def test_timeout_is_unavailable(self):
        def fake_run(argv, **kwargs):
            raise gate_hold.subprocess.TimeoutExpired(cmd=argv, timeout=1)
        gate_hold.subprocess.run = fake_run
        action, _ = gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)
        self.assertEqual(action, gate_hold.UNAVAILABLE)


_CURL_SHIM = r'''#!/usr/bin/env bash
d="$SHIM_DIR"
n=$(($(cat "$d/count" 2>/dev/null || echo 0) + 1))
echo "$n" >"$d/count"
cat >/dev/null
plan="$d/plan.$n"
[ -f "$plan" ] || plan="$d/plan.default"
rc=$(sed -n 1p "$plan")
code=$(sed -n 2p "$plan")
body=$(sed -n '3,$p' "$plan")
if [ "$rc" -ne 0 ]; then
  printf '\n000'
  exit "$rc"
fi
printf '%s\n%s' "$body" "$code"
'''


class TestProbeHumanAnswerRealClient(unittest.TestCase):
    """`probe_human_answer` against the real `linear-api.sh`, with only `curl`
    replaced (a PATH shim). The stubbed-subprocess tests above pin the
    decision table; these pin the contract between it and the bash client —
    BE-3: an unreadable comment list must reach the probe as a non-zero
    exit (UNAVAILABLE), never as `[]` (NOT_ANSWERED)."""

    ME = '{"data":{"viewer":{"id":"bot-1","name":"Fleet Bot"}}}'

    def setUp(self):
        self.lib_dir = Path(os.environ.get(
            'GATE_HOLD_TEST_TICKET_AUTO_LIB',
            str(REPO_ROOT / 'ticket-auto-pipeline' / 'lib')))
        self.tmp = tempfile.TemporaryDirectory()
        self.shim = Path(self.tmp.name)
        (self.shim / 'bin').mkdir()
        curl = self.shim / 'bin' / 'curl'
        curl.write_text(_CURL_SHIM)
        curl.chmod(0o755)
        self._saved_env = dict(os.environ)
        os.environ.update({
            'SHIM_DIR': str(self.shim),
            'PATH': f"{self.shim / 'bin'}:{os.environ.get('PATH', '')}",
            'LINEAR_API_KEY': 'lin_api_test',
            'LINEAR_API_URL': 'http://127.0.0.1:9/graphql',
            'LINEAR_RETRY_DELAYS': '0',
            'LINEAR_MAX_RETRIES': '0',
        })
        os.environ.pop('LOG_FILE', None)
        os.environ.pop('HB_LOG_FILE', None)

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self._saved_env)
        self.tmp.cleanup()

    def _plan(self, n, curl_rc, http_code, body=''):
        (self.shim / f'plan.{n}').write_text(f'{curl_rc}\n{http_code}\n{body}\n')

    def _probe(self):
        return gate_hold.probe_human_answer(
            'CRE-9', HOLD_ID, '2026-09-06T09:00:00Z', lib_dir=self.lib_dir)

    def test_comment_read_outage_is_unavailable(self):
        self._plan(1, 0, 200, self.ME)
        self._plan('default', 7, 0)
        action, detail = self._probe()
        self.assertEqual(action, gate_hold.UNAVAILABLE, detail)

    def test_unresolvable_issue_is_unavailable_not_not_answered(self):
        """`{"data":{"issue":null}}` used to come back as `[]`, exit 0 —
        indistinguishable from "nobody has replied yet"."""
        self._plan(1, 0, 200, self.ME)
        self._plan('default', 0, 200, '{"data":{"issue":null}}')
        action, detail = self._probe()
        self.assertEqual(action, gate_hold.UNAVAILABLE, detail)

    def test_comment_read_rate_limited_is_unavailable(self):
        self._plan(1, 0, 200, self.ME)
        self._plan('default', 0, 400, '{"errors":[{"message":"Rate limit '
                   'exceeded","extensions":{"code":"RATELIMITED"}}]}')
        action, detail = self._probe()
        self.assertEqual(action, gate_hold.UNAVAILABLE, detail)

    def test_genuinely_empty_comment_list_is_not_answered(self):
        self._plan(1, 0, 200, self.ME)
        self._plan('default', 0, 200,
                   '{"data":{"issue":{"comments":{"nodes":[]}}}}')
        action, detail = self._probe()
        self.assertEqual(action, gate_hold.NOT_ANSWERED, detail)


class _Proc:
    def __init__(self, returncode, stdout, stderr):
        self.returncode = returncode
        self.stdout = stdout
        self.stderr = stderr


class TestHoldAttemptExhaustion(unittest.TestCase):

    def setUp(self):
        self._saved = gate_hold.os.environ.pop('FLEET_HOLD_MAX_ATTEMPTS', None)

    def tearDown(self):
        if self._saved is not None:
            gate_hold.os.environ['FLEET_HOLD_MAX_ATTEMPTS'] = self._saved
        else:
            gate_hold.os.environ.pop('FLEET_HOLD_MAX_ATTEMPTS', None)

    def test_default_max_is_three(self):
        self.assertEqual(gate_hold.human_hold_max_attempts(), 3)

    def test_below_the_cap_does_not_exceed(self):
        self.assertFalse(gate_hold.human_hold_attempt_exceeds_max(2))

    def test_the_fourth_attempt_exceeds_the_default_cap(self):
        self.assertTrue(gate_hold.human_hold_attempt_exceeds_max(3))

    def test_configurable_cap(self):
        gate_hold.os.environ['FLEET_HOLD_MAX_ATTEMPTS'] = '1'
        self.assertTrue(gate_hold.human_hold_attempt_exceeds_max(1))
        self.assertFalse(gate_hold.human_hold_attempt_exceeds_max(0))

    def test_nonsense_value_falls_back_to_default(self):
        gate_hold.os.environ['FLEET_HOLD_MAX_ATTEMPTS'] = 'lots'
        self.assertEqual(gate_hold.human_hold_max_attempts(), 3)


class TestPostHumanHoldComment(unittest.TestCase):
    """post_human_hold_comment — fail-soft, and never invents a label."""

    def setUp(self):
        self._real_run = gate_hold.subprocess.run

    def tearDown(self):
        gate_hold.subprocess.run = self._real_run

    def test_success_posts_comment_and_applies_needs_info(self):
        calls = []

        def fake_run(argv, **kwargs):
            calls.append(argv)
            return _Proc(0, '', '')

        gate_hold.subprocess.run = fake_run
        lib_dir = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
        posted, labeled = gate_hold.post_human_hold_comment(
            'CRE-9', HOLD_ID, 'notes.md#AC-2', [(1, 'which archive?')],
            lib_dir=lib_dir)
        self.assertTrue(posted)
        # needs-info label application depends on flow.sh being resolvable
        # in this checkout — assert the comment call happened regardless.
        self.assertTrue(any('save_comment' in ' '.join(c) for c in calls
                            if isinstance(c, list)))

    def test_missing_linear_api_warns_on_stderr(self):
        import contextlib
        import io
        import tempfile

        buf = io.StringIO()
        with tempfile.TemporaryDirectory() as d, \
                contextlib.redirect_stderr(buf):
            posted, _ = gate_hold.post_human_hold_comment(
                'CRE-9', HOLD_ID, 'x', [(1, 'q?')], lib_dir=d)
        self.assertFalse(posted)
        self.assertIn('linear-api.sh not found', buf.getvalue())

    def test_comment_body_carries_hold_id_and_numbered_questions(self):
        captured = {}

        def fake_run(argv, **kwargs):
            if isinstance(argv, list) and 'save_comment' in ' '.join(argv):
                captured['body'] = kwargs.get('env', {}).get('BODY', '')
            return _Proc(0, '', '')

        gate_hold.subprocess.run = fake_run
        lib_dir = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
        gate_hold.post_human_hold_comment(
            'CRE-9', HOLD_ID, 'notes.md#AC-2',
            [(1, 'which archive?'), (2, 'csv or xlsx?')], lib_dir=lib_dir)
        self.assertIn(HOLD_ID, captured.get('body', ''))
        self.assertIn('1. which archive?', captured.get('body', ''))
        self.assertIn('2. csv or xlsx?', captured.get('body', ''))

    def test_linear_failure_degrades_without_raising(self):
        def fake_run(argv, **kwargs):
            return _Proc(1, '', 'boom')

        gate_hold.subprocess.run = fake_run
        lib_dir = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
        posted, labeled = gate_hold.post_human_hold_comment(
            'CRE-9', HOLD_ID, 'notes.md#AC-2', [(1, 'x?')], lib_dir=lib_dir)
        self.assertFalse(posted)
        self.assertFalse(labeled)

    def test_timeout_degrades_without_raising(self):
        def fake_run(argv, **kwargs):
            raise gate_hold.subprocess.TimeoutExpired(cmd=argv, timeout=1)

        gate_hold.subprocess.run = fake_run
        lib_dir = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
        posted, labeled = gate_hold.post_human_hold_comment(
            'CRE-9', HOLD_ID, 'notes.md#AC-2', [(1, 'x?')], lib_dir=lib_dir)
        self.assertFalse(posted)
        self.assertFalse(labeled)


class TestClearNeedsInfoOnRelease(unittest.TestCase):
    """clear_needs_info_on_release — the answered-hold half of the
    `needs-info` lifecycle. post_human_hold_comment applies the flag when a
    hold is created; before this, nothing deterministic cleared it when the
    human answered, so the ticket stayed FLAG_NEEDS_INFO/not-ready until a
    /ticket-approve or a full re-appraisal. Runs the real flow.sh against a
    throwaway REPOS_ROOT."""

    TID = 'TST-71'

    def setUp(self):
        import json as _json
        self._json = _json
        self.tmp = Path(tempfile.mkdtemp())
        self.repos = self.tmp / 'repos'
        self.logs = self.tmp / 'logs'
        self.logs.mkdir(parents=True)
        index = self.repos / '.ticket-auto' / 'initiatives' / '_index'
        index.mkdir(parents=True)
        (index / f'{self.TID}.initiative').write_text('INIT-1\n')
        self.manifest = (self.repos / '.ticket-auto' / 'initiatives' / 'INIT-1'
                         / 'tickets' / self.TID / 'planner' / 'manifest.json')
        self.manifest.parent.mkdir(parents=True)
        self.lib_dir = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
        self.env = {
            **os.environ,
            'REPOS_ROOT': str(self.repos),
            'FLEET_FENCE_ENFORCE': 'false',
            'FLEET_PIPELINE_LOG_DIR': str(self.logs),
            'LOG_FILE': str(self.logs / f'{self.TID}-pipeline.log'),
            'TICKET_FLOW_LOCK_DIR': str(self.logs),
            'CLAUDE_SKILLS_LIB': str(self.lib_dir),
        }

    def tearDown(self):
        import shutil
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _seed(self, flags):
        self.manifest.write_text(self._json.dumps({
            'type': 'feature', 'initiative': 'INIT-1', 'blocked_by': [],
            'dispatch': False, 'flags': flags}))

    def _manifest(self):
        return self._json.loads(self.manifest.read_text())

    def test_answered_hold_clears_a_set_needs_info_flag(self):
        self._seed(['needs-info'])
        result = gate_hold.clear_needs_info_on_release(
            self.TID, lib_dir=self.lib_dir, env=self.env)
        self.assertEqual(result, 'cleared')
        self.assertEqual(self._manifest().get('flags'), [])

    def test_no_flag_is_a_no_op_that_never_runs_flow(self):
        self._seed([])
        result = gate_hold.clear_needs_info_on_release(
            self.TID, lib_dir=self.lib_dir, env=self.env)
        self.assertEqual(result, 'absent')
        # flow.sh advances `rev` on every invocation; a no-op must not.
        self.assertNotIn('rev', self._manifest())

    def test_missing_lib_is_failsoft(self):
        result = gate_hold.clear_needs_info_on_release(
            self.TID, lib_dir=self.tmp / 'nowhere', env=self.env)
        self.assertEqual(result, 'unavailable')


class TestHoldIdThreading(GateHoldTestBase):
    """hold_id/hold_generation are carried from the row into every decision
    so the caller can release with store.release_hold's CAS guard."""

    def test_hold_id_and_generation_are_carried_through_every_action(self):
        for exit_code, lines in (
            (gate_hold.GATE_ENTRY_HELD, [HELD_LINE]),
            (gate_hold.GATE_ENTRY_PASS, [PASS_LINE]),
            (gate_hold.GATE_ENTRY_STOP, [STOP_LINE]),
            (127, []),
        ):
            d = self._reconcile(
                exit_code, lines,
                hold_id='hold:CRE-9:g3:a1', hold_generation=3)
            self.assertEqual(d.hold_id, 'hold:CRE-9:g3:a1')
            self.assertEqual(d.hold_generation, 3)

    def test_unregistered_kind_also_carries_hold_id(self):
        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9',
            {'hold_kind': 'human', 'hold_id': 'hold:CRE-9:g1:a1',
             'hold_generation': 1},
            str(self.log))
        self.assertEqual(d.hold_id, 'hold:CRE-9:g1:a1')
        self.assertEqual(d.hold_generation, 1)


# A stand-in gate-check.sh that decides only from the log it is handed, the
# way the real gate's _get_artifact_type does: an openspec artifact line in
# the log means the complex ticket is coherent and merely held; no artifact
# line means the gate defaults to simple-fix and gate-stops on a mismatch.
_FAKE_GATE_SH = r"""#!/usr/bin/env bash
LOG="$2"
if grep -q '|EXEC|create-artifact|done|openspec' "$LOG"; then
  echo "2026-09-03T10:00:00Z|GATE|gate|fail|held: complex ticket" >> "$LOG"
  exit 1
fi
echo "2026-09-03T10:00:00Z|META|gate-stop|fail|COMPLEXITY_ARTIFACT_MISMATCH — complexity=complex artifact=simple-fix" >> "$LOG"
exit 2
"""


class TestProbeSeesTheRealLog(GateHoldTestBase):
    """Regression (#529): the reconcile probe ran gate-check.sh against an
    EMPTY scratch log, so `_get_artifact_type` never saw the ticket's
    `EXEC|create-artifact|done|openspec` line, defaulted to simple-fix, and
    every held complex ticket gate-stopped COMPLEXITY_ARTIFACT_MISMATCH on
    every pass. The probe must evaluate the same facts the in-session gate
    would — the real log's — while still writing nothing on a no-change
    poll."""

    def setUp(self):
        super().setUp()
        self.lib = Path(self.tmp) / 'lib'
        self.lib.mkdir()
        (self.lib / 'gate-check.sh').write_text(_FAKE_GATE_SH)
        with open(self.log, 'a') as fh:
            fh.write('2026-09-03T09:10:00Z|META|artifact|info|'
                     'plan:openspec/changes/some-change\n'
                     '2026-09-03T09:10:00Z|EXEC|create-artifact|done|openspec\n'
                     + GATE_HELD_MARKER + '\n')

    def test_held_complex_openspec_ticket_stays_held(self):
        before = self._log_lines()
        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9', {'hold_kind': 'gate'}, str(self.log),
            lib_dir=str(self.lib))
        self.assertEqual(d.action, gate_hold.HOLD, d.detail)
        self.assertEqual(self._log_lines(), before)

    def test_probe_returns_only_the_lines_it_added(self):
        code, lines = gate_hold.run_entry_gate(
            'CRE-9', lib_dir=str(self.lib), log_file=str(self.log))
        self.assertEqual(code, gate_hold.GATE_ENTRY_HELD)
        self.assertEqual(
            lines, ['2026-09-03T10:00:00Z|GATE|gate|fail|held: complex ticket'])

    def test_probe_never_writes_to_the_real_log(self):
        before = self.log.read_text()
        gate_hold.run_entry_gate(
            'CRE-9', lib_dir=str(self.lib), log_file=str(self.log))
        self.assertEqual(self.log.read_text(), before)


class TestGateStopIsOneShot(GateHoldTestBase):
    """Regression (#529): a GATE_STOP left the row held, so the next pass
    re-probed and re-appended the same gate-stop pair — ~350 times for one
    ticket. Once a gate-stop has been recorded for this hold, later passes
    must neither probe nor write again."""

    HOLD_ID = 'hold:CRE-9:g1:a0'
    HELD_AT = '2026-09-03T09:30:00Z'

    def _row(self):
        return {'hold_kind': 'gate', 'hold_id': self.HOLD_ID,
                'held_at': self.HELD_AT}

    def test_recorded_gate_stop_suppresses_the_next_probe(self):
        with open(self.log, 'a') as fh:
            fh.write('2026-09-03T09:40:00Z|META|gate-stop|fail|' +
                     gate_hold.gate_stop_marker_msg(
                         'GATE_HOLD_RECONCILE_FAILED', self.HOLD_ID) + '\n')
        before = self._log_lines()
        calls = []

        def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            calls.append(tid)
            return gate_hold.GATE_ENTRY_STOP, [STOP_LINE]

        d = gate_hold.reconcile_hold(self.table, 'CRE-9', self._row(),
                                     str(self.log), entry_gate=probe)
        self.assertEqual(calls, [])
        self.assertNotEqual(d.action, gate_hold.GATE_STOP)
        self.assertEqual(self._log_lines(), before)

    def test_a_gate_stop_from_an_earlier_hold_does_not_suppress(self):
        """Same hold_id minted again later (attempt 0 is reused) gets a fresh
        held_at — a stop that predates it belongs to the earlier hold."""
        with open(self.log, 'a') as fh:
            fh.write('2026-09-03T09:00:00Z|META|gate-stop|fail|' +
                     gate_hold.gate_stop_marker_msg(
                         'GATE_HOLD_RECONCILE_FAILED', self.HOLD_ID) + '\n')
        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9', self._row(), str(self.log),
            entry_gate=_gate(gate_hold.GATE_ENTRY_HELD, [HELD_LINE]))
        self.assertEqual(d.action, gate_hold.HOLD)
        self.assertEqual(d.detail, 'still held')

    def test_marker_keeps_the_code_as_its_prefix(self):
        """exit-path.sh classifies `gate-stop:<CODE>*` by prefix."""
        msg = gate_hold.gate_stop_marker_msg('RECONCILE_EXHAUSTED', self.HOLD_ID)
        self.assertTrue(msg.startswith('RECONCILE_EXHAUSTED'))
        self.assertIn(self.HOLD_ID, msg)
        self.assertNotIn('|', msg)


class TestNeverReapprove(GateHoldTestBase):
    """--mode reapprove writes APPROVAL_REVOKED on any non-pass and would
    gate-stop a ticket whose human simply has not looked yet — the entry
    probe must never take that path."""

    def test_run_entry_gate_always_passes_mode_entry(self):
        captured = {}
        real_run = gate_hold.subprocess.run

        def _capture(argv, **kwargs):
            captured['argv'] = argv
            raise gate_hold.subprocess.TimeoutExpired(cmd=argv, timeout=1)

        gate_hold.subprocess.run = _capture
        lib_dir = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
        try:
            gate_hold.run_entry_gate('CRE-9', lib_dir=str(lib_dir))
        finally:
            gate_hold.subprocess.run = real_run

        argv = captured.get('argv', [])
        self.assertIn('entry', argv)
        self.assertNotIn('reapprove', argv)


class TestCadence(unittest.TestCase):

    def setUp(self):
        self._saved = gate_hold.os.environ.pop(
            'FLEET_GATE_RECONCILE_INTERVAL', None)

    def tearDown(self):
        if self._saved is not None:
            gate_hold.os.environ['FLEET_GATE_RECONCILE_INTERVAL'] = self._saved
        else:
            gate_hold.os.environ.pop('FLEET_GATE_RECONCILE_INTERVAL', None)

    def test_default_interval_is_five_minutes(self):
        self.assertEqual(gate_hold.reconcile_interval_secs(), 300)

    def test_interval_is_configurable(self):
        gate_hold.os.environ['FLEET_GATE_RECONCILE_INTERVAL'] = '60'
        self.assertEqual(gate_hold.reconcile_interval_secs(), 60)

    def test_a_nonsense_interval_falls_back_to_the_default(self):
        gate_hold.os.environ['FLEET_GATE_RECONCILE_INTERVAL'] = 'soon'
        self.assertEqual(gate_hold.reconcile_interval_secs(), 300)

    def test_a_zero_interval_falls_back_rather_than_spinning(self):
        gate_hold.os.environ['FLEET_GATE_RECONCILE_INTERVAL'] = '0'
        self.assertEqual(gate_hold.reconcile_interval_secs(), 300)

    def test_never_run_is_due_immediately(self):
        self.assertTrue(gate_hold.is_due(None))

    def test_a_recent_pass_is_not_due(self):
        self.assertFalse(gate_hold.is_due(1000.0, now=1100.0, interval=300))

    def test_an_elapsed_interval_is_due(self):
        self.assertTrue(gate_hold.is_due(1000.0, now=1400.0, interval=300))


class ApprovalHoldReasonsTest(unittest.TestCase):
    def test_plan_changed_hold_is_an_approval_hold(self):
        """gate-check.sh's PLAN_CHANGED_SINCE_APPROVAL hold is released only
        by a person running approve.sh again, so the intake pass must turn
        it into a gate row like a complex-ticket hold."""
        from fleetd import supervisor
        self.assertIn('plan-changed-since-approval',
                      supervisor._GATE_HOLD_APPROVAL_REASONS)
        self.assertNotIn('linear-fetch-failed',
                         supervisor._GATE_HOLD_APPROVAL_REASONS)

    def test_reapprove_holds_are_approval_holds(self):
        """GitHub #820 follow-up: the reapprove gate's two hold reasons get
        a row too; before, such a ticket was invisible to the fleet."""
        from fleetd import supervisor
        self.assertTrue(gate_hold.REAPPROVE_HOLD_REASONS
                        <= supervisor._GATE_HOLD_APPROVAL_REASONS)

    #: The holds gate-check.sh emits that wait for something other than a
    #: person's approval (the tracker, the ticket's content), so fleetd
    #: makes no approval row for them.
    NOT_APPROVAL = frozenset({
        'linear-fetch-failed', 'critique-score-below-threshold',
        'verification-prerequisites-missing',
        'critique-cross-validation-failed'})

    def _emitted_reasons(self):
        """Every reason `_gate_emit_held` is called with in gate-check.sh.
        `_gate_plan_hold`'s `${step}-plan-changed` is written out for the
        one step other than `gate` it is called with."""
        text = (TICKET_AUTO_LIB / 'gate-check.sh').read_text()
        found = set(re.findall(r'_gate_emit_held\s+"([^"]*)"', text))
        steps = set(re.findall(r'_gate_plan_hold[ \t]+"?([a-z]+)"?', text))
        self.assertIn('${step}-plan-changed', found)
        found.discard('${step}-plan-changed')
        found |= {f'{step}-plan-changed' for step in steps - {'gate'}}
        self.assertFalse({r for r in found if '$' in r}, found)
        return found

    def test_gate_checks_approval_holds_are_fleetds(self):
        """#941: the approval hold reasons gate-check.sh emits and fleetd's
        `_GATE_HOLD_APPROVAL_REASONS` are the same set. A new hold reason
        fails here until it is put in one of the two sets."""
        from fleetd import supervisor
        emitted = self._emitted_reasons()
        self.assertEqual(emitted - self.NOT_APPROVAL,
                         set(supervisor._GATE_HOLD_APPROVAL_REASONS))
        self.assertTrue(self.NOT_APPROVAL <= emitted,
                        self.NOT_APPROVAL - emitted)



# ── Reapprove-gate holds (GitHub #820 follow-up) ────────────────────────────
# `gate-check.sh --mode reapprove` holds with `reapprove-needs-human` or
# `reapprove-plan-changed`. fleetd must make a row for those holds and probe
# them with `--mode reapprove`, so they release on the reapprove rule (a
# person's approval of the current plan), never on the entry gate's.

REAPPROVE_HELD_LINE = (
    '2026-09-03T10:00:00Z|GATE|reapprove|fail|held: the amended plan needs '
    "a person's approval")
REAPPROVE_DONE_LINE = '2026-09-03T10:00:00Z|GATE|reapprove|done|'


class TestReapproveHoldProbe(GateHoldTestBase):
    """The 'gate' predicate picks its probe by the row's hold_reason."""

    def _probes(self, entry_code, reapprove_code):
        calls = []

        def entry(tid, hb_log_file='', lib_dir=None, log_file=''):
            calls.append('entry')
            return entry_code, [HELD_LINE]

        def reapprove(tid, hb_log_file='', lib_dir=None, log_file=''):
            calls.append('reapprove')
            lines = ([REAPPROVE_DONE_LINE]
                     if reapprove_code == gate_hold.GATE_ENTRY_PASS
                     else [REAPPROVE_HELD_LINE])
            return reapprove_code, lines

        return calls, entry, reapprove

    def _run(self, reason, entry_code, reapprove_code):
        calls, entry, reapprove = self._probes(entry_code, reapprove_code)
        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9',
            {'hold_kind': 'gate', 'hold_reason': reason,
             'position': 'STEP_4'},
            str(self.log), entry_gate=entry, reapprove_gate=reapprove)
        return d, calls

    def test_reapprove_reasons_are_the_ones_gate_check_emits(self):
        self.assertEqual(
            gate_hold.REAPPROVE_HOLD_REASONS,
            {'reapprove-needs-human', 'reapprove-plan-changed'})

    def test_reapprove_hold_is_probed_with_the_reapprove_gate(self):
        for reason in sorted(gate_hold.REAPPROVE_HOLD_REASONS):
            d, calls = self._run(reason, gate_hold.GATE_ENTRY_PASS,
                                 gate_hold.GATE_ENTRY_HELD)
            self.assertEqual(calls, ['reapprove'], reason)
            self.assertEqual(d.action, gate_hold.HOLD, reason)

    def test_still_held_reapprove_poll_writes_nothing(self):
        before = self._log_lines()
        self._run('reapprove-needs-human', gate_hold.GATE_ENTRY_PASS,
                  gate_hold.GATE_ENTRY_HELD)
        self.assertEqual(self._log_lines(), before)

    def test_reapprove_pass_releases_and_records_the_release_line(self):
        d, calls = self._run('reapprove-plan-changed',
                             gate_hold.GATE_ENTRY_HELD,
                             gate_hold.GATE_ENTRY_PASS)
        self.assertEqual(calls, ['reapprove'])
        self.assertEqual(d.action, gate_hold.RELEASE)
        self.assertIn(REAPPROVE_DONE_LINE, self._log_lines())

    def test_reapprove_revoked_is_a_gate_stop(self):
        d, _ = self._run('reapprove-needs-human', gate_hold.GATE_ENTRY_PASS,
                         gate_hold.GATE_ENTRY_STOP)
        self.assertEqual(d.action, gate_hold.GATE_STOP)
        self.assertIn('reapprove gate', d.detail)

    def test_entry_gate_hold_still_uses_the_entry_gate(self):
        for reason in ('complex-ticket', 'manual-mode', 'default-fallback',
                       'plan-changed-since-approval', ''):
            d, calls = self._run(reason, gate_hold.GATE_ENTRY_HELD,
                                 gate_hold.GATE_ENTRY_PASS)
            self.assertEqual(calls, ['entry'], reason)
            self.assertEqual(d.action, gate_hold.HOLD, reason)
            self.assertEqual(d.detail, 'still held', reason)

    def test_run_reapprove_gate_passes_mode_reapprove(self):
        captured = {}
        real_run = gate_hold.subprocess.run

        def _capture(argv, **kwargs):
            captured['argv'] = argv
            raise gate_hold.subprocess.TimeoutExpired(cmd=argv, timeout=1)

        gate_hold.subprocess.run = _capture
        lib_dir = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
        try:
            code, _ = gate_hold.run_reapprove_gate(
                'CRE-9', lib_dir=str(lib_dir))
        finally:
            gate_hold.subprocess.run = real_run
        self.assertIsNone(code)
        self.assertEqual(captured.get('argv', [])[-2:],
                         ['--mode', 'reapprove'])


# A stand-in gate-check.sh for the end-to-end test below. The approval rule
# itself is gate-check.sh's and is tested in lib/tests/test-gate-check.sh;
# this stand-in answers from a file so the test can play "a person ran
# approve.sh". Like the real gate it emits gate-released to the outbox on a
# pass. Every probe appends its mode to $FAKE_GATE_CALLS.
_FAKE_MODE_GATE_SH = r"""#!/usr/bin/env bash
TID="$1"; LOG="$2"; MODE="$5"
echo "$MODE" >> "$FAKE_GATE_CALLS"
if [ "$MODE" = "reapprove" ]; then
  if [ "$(cat "$FAKE_APPROVAL" 2>/dev/null)" = "human" ]; then
    echo "2026-09-23T01:00:00Z|GATE|reapprove|done|" >> "$LOG"
    printf '%s\n' '{"seq":99,"tid":"'"$TID"'","ts":"2026-09-23T01:00:00Z","gen":0,"event":"gate-released","data":{"provenance":"human"}}' >> "$FAKE_OUTBOX"
    exit 0
  fi
  echo "2026-09-23T01:00:00Z|GATE|reapprove|fail|held: needs a person" >> "$LOG"
  exit 1
fi
echo "2026-09-23T01:00:00Z|GATE|gate|fail|held: complex ticket" >> "$LOG"
exit 1
"""


class TestReapproveHoldIntakeToRelease(unittest.TestCase):
    """Intake creates the row, the reconcile pass probes `--mode reapprove`,
    and the row releases only once a person's approval exists."""

    TID = 'TST-RA1'

    def setUp(self):
        self.workspace = Path(tempfile.mkdtemp(prefix='fleetd-reapprove-'))
        self.lib = self.workspace / 'lib'
        self.lib.mkdir()
        (self.lib / 'gate-check.sh').write_text(_FAKE_MODE_GATE_SH)
        self.calls = self.workspace / 'gate-calls.txt'
        self.approval = self.workspace / 'approval.txt'
        self.approval.write_text('policy')
        self._saved = {k: os.environ.get(k) for k in (
            'CLAUDE_SKILLS_LIB', 'FLEET_PIPELINE_LOG_DIR', 'FAKE_GATE_CALLS',
            'FAKE_APPROVAL', 'FAKE_OUTBOX')}
        os.environ['CLAUDE_SKILLS_LIB'] = str(self.lib)
        os.environ['FLEET_PIPELINE_LOG_DIR'] = str(self.workspace)
        os.environ['FAKE_GATE_CALLS'] = str(self.calls)
        os.environ['FAKE_APPROVAL'] = str(self.approval)

    def tearDown(self):
        for k, v in self._saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.workspace, ignore_errors=True)

    def _seed(self, tid, reason, held_line):
        log = self.workspace / f'{tid}-pipeline.log'
        log.write_text('\n'.join([
            '2026-09-23T00:00:00Z|META|schema|info|1',
            held_line,
            '2026-09-23T00:02:00Z|META|outcome|info|held: gate',
        ]) + '\n')
        outbox = self.workspace / f'{tid}-outbox.jsonl'
        outbox.write_text(json.dumps({
            'seq': 1, 'tid': tid, 'ts': '2026-09-23T00:01:00Z', 'gen': 0,
            'event': 'gate-held', 'data': {'reason': reason}}) + '\n')
        os.environ['FAKE_OUTBOX'] = str(outbox)
        return log

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(state_dir=str(self.workspace),
                          pidfile=str(self.workspace / 'test.pid'),
                          spawn_enabled=False)

    def _row(self, tid):
        from fleetd import store
        with store.open_store(self.workspace) as st:
            return st.get_ticket(tid) or {}

    def _modes(self):
        if not self.calls.exists():
            return []
        return self.calls.read_text().split()

    def test_reapprove_hold_row_created_then_released_on_human_approval(self):
        log = self._seed(self.TID, 'reapprove-needs-human',
                         '2026-09-23T00:01:00Z|GATE|reapprove|fail|held: the '
                         "amended plan needs a person's approval")
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
            row = self._row(self.TID)
            self.assertEqual(row.get('held'), 1)
            self.assertEqual(row.get('hold_kind'), 'gate')
            self.assertEqual(row.get('hold_reason'), 'reapprove-needs-human')

            # Only a policy approval: still held, nothing written.
            before = log.read_text()
            sup._hold_reconcile_pass()
            self.assertEqual(self._modes(), ['reapprove'])
            self.assertEqual(self._row(self.TID).get('held'), 1)
            self.assertEqual(log.read_text(), before)

            # A person runs approve.sh: the next pass releases the row.
            self.approval.write_text('human')
            sup._hold_reconcile_pass()
            self.assertEqual(self._modes(), ['reapprove', 'reapprove'])
            self.assertEqual(self._row(self.TID).get('held'), 0)
            self.assertIn('|GATE|reapprove|done|', log.read_text())

            # The released hold is not re-created by a later intake pass.
            sup._gate_hold_intake_pass()
            self.assertEqual(self._row(self.TID).get('held'), 0)
        finally:
            sup.release_lock()

    def test_plan_changed_reapprove_hold_gets_a_row(self):
        self._seed(self.TID, 'reapprove-plan-changed',
                   '2026-09-23T00:01:00Z|GATE|reapprove|fail|held: '
                   'PLAN_CHANGED_SINCE_APPROVAL')
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
        finally:
            sup.release_lock()
        row = self._row(self.TID)
        self.assertEqual(row.get('held'), 1)
        self.assertEqual(row.get('hold_reason'), 'reapprove-plan-changed')

    def test_entry_gate_hold_unchanged(self):
        """A complex-ticket entry hold still gets its row and is still
        probed with `--mode entry`, never `--mode reapprove`."""
        tid = 'TST-RA2'
        log = self._seed(tid, 'complex-ticket',
                         '2026-09-23T00:01:00Z|GATE|gate|fail|held: complex '
                         'ticket')
        self.approval.write_text('human')
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
            self.assertEqual(self._row(tid).get('hold_reason'),
                             'complex-ticket')
            before = log.read_text()
            sup._hold_reconcile_pass()
        finally:
            sup.release_lock()
        self.assertEqual(self._modes(), ['entry'])
        self.assertEqual(self._row(tid).get('held'), 1)
        self.assertEqual(log.read_text(), before)


# ── gate-hold-notify ───────────────────────────────────────────────────────

FLEET_LIB = REPO_ROOT / 'fleet-controller' / 'lib'
APPROVE_CMD = 'bash ~/.claude/skills/ticket-approve/approve.sh {tid}'


class TestGateHoldReasonText(unittest.TestCase):
    """Each approval-type reason maps to its own plain sentence, and the
    comment always names the exact command a person runs."""

    def test_table_covers_every_intake_reason(self):
        from fleetd import supervisor
        self.assertEqual(set(gate_hold.GATE_HOLD_REASON_TEXT),
                         set(supervisor._GATE_HOLD_APPROVAL_REASONS))

    def test_each_reason_has_its_own_sentence_in_the_comment(self):
        seen = set()
        for reason, sentence in gate_hold.GATE_HOLD_REASON_TEXT.items():
            with self.subTest(reason=reason):
                body = gate_hold.gate_hold_comment_body(
                    'TST-9', 'hold:TST-9:g0:a0', reason)
                self.assertIn(f'**Why:** {sentence}', body)
                if reason in gate_hold.NO_APPROVAL_HOLD_REASONS:
                    # No approval ends such a hold: no command is named.
                    self.assertNotIn('approve.sh', body)
                    self.assertIn('nothing to approve', body)
                else:
                    self.assertIn(APPROVE_CMD.format(tid='TST-9'), body)
                    self.assertIn('own terminal, from the tickets root',
                                  body)
                self.assertIn('`hold:TST-9:g0:a0`', body)
                # The raw reason id is never what a person reads.
                self.assertNotIn(reason, body)
                seen.add(sentence)
        self.assertEqual(len(seen), len(gate_hold.GATE_HOLD_REASON_TEXT))

    def test_specific_sentences(self):
        text = gate_hold.gate_hold_reason_text
        self.assertIn('complex ticket', text('complex-ticket'))
        self.assertIn('manual mode', text('manual-mode'))
        self.assertIn('could not approve', text('default-fallback'))
        self.assertIn('changed after it was approved',
                      text('plan-changed-since-approval'))
        self.assertIn('amended', text('reapprove-needs-human'))
        self.assertIn('changed after a person approved',
                      text('reapprove-plan-changed'))
        # auto-mode-no-complexity-hold D8, the exact sentence.
        self.assertEqual(
            text('open-human-questions'),
            'The plan has a question that only a person can answer, so the '
            "ticket waits for a person's approval.")

    def test_no_browser_hold_sentence_is_the_pipelines(self):
        """The no-browser switch (VERIFY_NO_BROWSER): one sentence in
        fleetd, in the pipeline's verify-mode.sh and hold-question.sh, and
        in fleet-notify.sh, which knows the hold by it."""
        want = gate_hold.GATE_HOLD_REASON_TEXT['verify-browser-forbidden']
        for label, text in (
                ('verify-mode.sh', f'source "{TICKET_AUTO_LIB}/verify-mode.sh"'
                                   '; verify_no_browser_reason'),
                ('hold-question.sh',
                 f'bash "{TICKET_AUTO_LIB}/hold-question.sh" reason '
                 'verify-browser-forbidden'),
                ('fleet-notify.sh',
                 f'source "{FLEET_LIB}/fleet-notify.sh" >/dev/null 2>&1; '
                 'printf "%s\n" "$_FLEET_NO_BROWSER_WHY"')):
            with self.subTest(label):
                out = subprocess.run(['bash', '-c', text],
                                     capture_output=True, text=True,
                                     timeout=30).stdout.strip()
                self.assertEqual(out, want)
        for word in ('VERIFY_NO_BROWSER=true', 'host with a browser',
                     'Verify mode: api-only', 'counts as browser'):
            self.assertIn(word, want)
        self.assertEqual(
            gate_hold.MANAGED_HOLD_TEXT['verify-browser-forbidden'], want)
        self.assertIn(want, gate_hold.managed_hold_text(
            'TST-9', 'verify-browser-forbidden'))

    def test_no_browser_hold_is_a_row_and_no_approval(self):
        from fleetd import supervisor
        self.assertIn('verify-browser-forbidden',
                      supervisor._GATE_HOLD_APPROVAL_REASONS)
        self.assertEqual(gate_hold.NO_APPROVAL_HOLD_REASONS,
                         {'verify-browser-forbidden'})
        # Probed with the entry gate, never the reapprove gate, and never
        # released by a policy approval alone.
        self.assertNotIn('verify-browser-forbidden',
                         gate_hold.REAPPROVE_HOLD_REASONS)
        self.assertNotIn('verify-browser-forbidden',
                         gate_hold.POLICY_RELEASED_IN_AUTO)

    def test_unknown_reason_gets_fallback_not_raw_value(self):
        body = gate_hold.gate_hold_comment_body('TST-9', 'h', 'sk-secret-xyz')
        self.assertNotIn('sk-secret-xyz', body)
        self.assertIn(gate_hold._GATE_HOLD_REASON_FALLBACK, body)


_FAKE_LINEAR_API_SH = r"""
save_comment() {
  printf '%s\n---\n%s\n' "$1" "$2" >>"$FAKE_COMMENT_LOG"
  return "${FAKE_COMMENT_RC:-0}"
}
"""


class TestPostGateHoldComment(unittest.TestCase):
    """post_gate_hold_comment: the `save_comment` path, fail-soft."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix='fleetd-gh-comment-'))
        self.lib = self.dir / 'lib'
        self.lib.mkdir()
        (self.lib / 'linear-api.sh').write_text(_FAKE_LINEAR_API_SH)
        self.log = self.dir / 'comments.txt'
        self._saved = {k: os.environ.get(k)
                       for k in ('FAKE_COMMENT_LOG', 'FAKE_COMMENT_RC')}
        os.environ['FAKE_COMMENT_LOG'] = str(self.log)

    def tearDown(self):
        for k, v in self._saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.dir, ignore_errors=True)

    def test_posts_the_body(self):
        ok = gate_hold.post_gate_hold_comment(
            'TST-7', 'hold:TST-7:g0:a0', 'complex-ticket', lib_dir=self.lib)
        self.assertTrue(ok)
        text = self.log.read_text()
        self.assertTrue(text.startswith('TST-7\n'))
        self.assertIn(gate_hold.GATE_HOLD_REASON_TEXT['complex-ticket'], text)
        self.assertIn(APPROVE_CMD.format(tid='TST-7'), text)

    def test_failed_post_returns_false(self):
        os.environ['FAKE_COMMENT_RC'] = '1'
        self.assertFalse(gate_hold.post_gate_hold_comment(
            'TST-7', 'h', 'manual-mode', lib_dir=self.lib))

    def test_missing_client_returns_false(self):
        self.assertFalse(gate_hold.post_gate_hold_comment(
            'TST-7', 'h', 'manual-mode', lib_dir=self.dir / 'nope'))


class _IntakeBase(unittest.TestCase):
    """A real store and supervisor; the comment and notify are recorded."""

    def setUp(self):
        from fleetd import supervisor
        self.supervisor_mod = supervisor
        self.workspace = Path(tempfile.mkdtemp(prefix='fleetd-gh-notify-'))
        self._saved = {k: os.environ.get(k) for k in (
            'FLEET_PIPELINE_LOG_DIR', 'FLEET_GATE_HOLD_NOTIFY')}
        os.environ['FLEET_PIPELINE_LOG_DIR'] = str(self.workspace)
        os.environ.pop('FLEET_GATE_HOLD_NOTIFY', None)
        self.comments = []
        self.notifies = []
        self.human = []
        self._real = (gate_hold.post_gate_hold_comment,
                      supervisor._notify_gate_held,
                      gate_hold.post_human_hold_comment,
                      supervisor._notify_hold)
        gate_hold.post_gate_hold_comment = (
            lambda *a, **k: self.comments.append(a) or True)
        supervisor._notify_gate_held = (
            lambda *a, **k: self.notifies.append(a))
        gate_hold.post_human_hold_comment = (
            lambda *a, **k: self.human.append(('comment', a)) or (True, True))
        supervisor._notify_hold = (
            lambda *a, **k: self.human.append(('notify', a)))
        self.sups = []

    def tearDown(self):
        (gate_hold.post_gate_hold_comment,
         self.supervisor_mod._notify_gate_held,
         gate_hold.post_human_hold_comment,
         self.supervisor_mod._notify_hold) = self._real
        for sup in self.sups:
            sup.release_lock()
        for k, v in self._saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.workspace, ignore_errors=True)

    def _sup(self):
        """A fresh Supervisor: a second one is a fleetd restart."""
        for sup in self.sups:
            sup.release_lock()
        sup = self.supervisor_mod.Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'), spawn_enabled=False)
        sup.acquire_lock()
        self.sups = [sup]
        return sup

    def _seed_gate(self, tid, reason):
        (self.workspace / f'{tid}-pipeline.log').write_text(
            '2026-09-23T00:00:00Z|META|schema|info|1\n'
            '2026-09-23T00:01:00Z|GATE|gate|fail|held: complex ticket\n')
        self._append_event(tid, 1, 'gate-held', {'reason': reason})

    def _append_event(self, tid, seq, event, data):
        with open(self.workspace / f'{tid}-outbox.jsonl', 'a') as fh:
            fh.write(json.dumps({
                'seq': seq, 'tid': tid, 'ts': '2026-09-23T00:01:00Z',
                'gen': 0, 'event': event, 'data': data}) + '\n')

    def _row(self, tid):
        from fleetd import store
        with store.open_store(self.workspace) as st:
            return st.get_ticket(tid) or {}


class TestGateHoldIntakeNotify(_IntakeBase):

    def test_first_intake_posts_and_notifies_once(self):
        self._seed_gate('TST-N1', 'complex-ticket')
        self._sup()._gate_hold_intake_pass()
        row = self._row('TST-N1')
        self.assertEqual(row.get('held'), 1)
        self.assertEqual(len(self.comments), 1)
        tid, hold_id, reason = self.comments[0]
        self.assertEqual((tid, reason), ('TST-N1', 'complex-ticket'))
        self.assertEqual(hold_id, row['hold_id'])
        self.assertEqual(len(self.notifies), 1)
        _lib, state_dir, ntid, nhold_id, why = self.notifies[0]
        self.assertEqual(ntid, 'TST-N1')
        self.assertEqual(Path(state_dir), self.workspace)
        self.assertEqual(nhold_id, row['hold_id'])
        self.assertEqual(why, gate_hold.GATE_HOLD_REASON_TEXT['complex-ticket'])
        self.assertEqual(self.human, [])

    def test_second_pass_restart_and_repeated_event_post_nothing(self):
        self._seed_gate('TST-N2', 'manual-mode')
        self._sup()._gate_hold_intake_pass()
        self._sup()._gate_hold_intake_pass()  # second pass
        self._sup()._gate_hold_intake_pass()  # fleetd restart
        # The gate holds again while the row is still held.
        self._append_event('TST-N2', 2, 'gate-held', {'reason': 'manual-mode'})
        self._sup()._gate_hold_intake_pass()
        self.assertEqual(len(self.comments), 1)
        self.assertEqual(len(self.notifies), 1)

    def test_each_reason_is_passed_through(self):
        for i, reason in enumerate(sorted(gate_hold.GATE_HOLD_REASON_TEXT)):
            self._seed_gate(f'TST-R{i}', reason)
        self._sup()._gate_hold_intake_pass()
        got = {c[0]: c[2] for c in self.comments}
        want = {f'TST-R{i}': r for i, r in
                enumerate(sorted(gate_hold.GATE_HOLD_REASON_TEXT))}
        self.assertEqual(got, want)
        whys = {n[2]: n[4] for n in self.notifies}
        self.assertEqual(
            whys, {t: gate_hold.GATE_HOLD_REASON_TEXT[r]
                   for t, r in want.items()})

    def test_no_browser_hold_gets_a_row_one_comment_and_one_notice(self):
        """VERIFY_NO_BROWSER: the held ticket is a gate row (so nothing
        starts it again), announced once, with no approval question."""
        asked = []
        real = self.supervisor_mod._gate_hold_question
        self.supervisor_mod._gate_hold_question = (
            lambda *a, **k: asked.append(a) or 'never shown')
        try:
            self._seed_gate('TST-NB', 'verify-browser-forbidden')
            sup = self._sup()
            sup._gate_hold_intake_pass()
            sup._gate_hold_intake_pass()
        finally:
            self.supervisor_mod._gate_hold_question = real
        row = self._row('TST-NB')
        self.assertEqual((row.get('held'), row.get('hold_kind')), (1, 'gate'))
        self.assertEqual(row.get('hold_reason'), 'verify-browser-forbidden')
        self.assertEqual(len(self.comments), 1)
        self.assertEqual(self.comments[0][2], 'verify-browser-forbidden')
        self.assertEqual(len(self.notifies), 1)
        self.assertEqual(
            self.notifies[0][4],
            gate_hold.GATE_HOLD_REASON_TEXT['verify-browser-forbidden'])
        self.assertEqual(asked, [])

    def test_content_hold_posts_nothing(self):
        self._seed_gate('TST-N3', 'linear-fetch-failed')
        self._sup()._gate_hold_intake_pass()
        self.assertEqual((self.comments, self.notifies), ([], []))

    def test_flag_off_creates_row_but_posts_nothing(self):
        os.environ['FLEET_GATE_HOLD_NOTIFY'] = 'false'
        self._seed_gate('TST-N4', 'complex-ticket')
        self._sup()._gate_hold_intake_pass()
        self.assertEqual(self._row('TST-N4').get('held'), 1)
        self.assertEqual((self.comments, self.notifies), ([], []))

    def test_human_hold_unchanged(self):
        record = {'schema_version': 1, 'phase': 'IMPLEMENT',
                  'reason': 'CREDENTIALS_MISSING', 'blocks': 'AC1',
                  'supersedes': '', 'parse_status': 'ok', 'parse_error': '',
                  'questions': [{'id': 1, 'text': 'Which user?'}]}
        (self.workspace / 'TST-H1-pipeline.log').write_text(
            '2026-09-08T00:00:00Z|META|schema|info|1\n'
            f'2026-09-08T00:01:00Z|META|human-hold|waiting|'
            f'{json.dumps(record)}\n')
        sup = self._sup()
        sup._human_hold_intake_pass()
        sup._gate_hold_intake_pass()
        sup._human_hold_intake_pass()
        self.assertEqual(self._row('TST-H1').get('hold_kind'), 'human')
        self.assertEqual([k for k, _ in self.human], ['comment', 'notify'])
        self.assertEqual((self.comments, self.notifies), ([], []))


class TestT38DeletedHumanHoldLine(_IntakeBase):
    """T38 (design D6): "A hold is a store row or a control-hold entry, not
    a log line, so deleting a hold line releases nothing. The one residual:
    a `META|human-hold` line deleted before fleetd's intake reads it is
    never seen.\""""

    TID = 'TST-T38'

    def _record(self):
        return {'schema_version': 1, 'phase': 'IMPLEMENT',
                'reason': 'CREDENTIALS_MISSING', 'blocks': 'AC1',
                'supersedes': '', 'parse_status': 'ok', 'parse_error': '',
                'questions': [{'id': 1, 'text': 'Which user?'}]}

    def _log(self, with_hold):
        lines = '2026-12-14T00:00:00Z|META|schema|info|1\n'
        if with_hold:
            lines += ('2026-12-14T00:01:00Z|META|human-hold|waiting|'
                      f'{json.dumps(self._record())}\n')
        (self.workspace / f'{self.TID}-pipeline.log').write_text(lines)

    def _held(self):
        return self.supervisor_mod._store_ticket_is_held(
            self.workspace, self.TID)

    def test_t38_a_hold_line_deleted_after_intake_releases_nothing(self):
        """T38: deleting the hold line after intake leaves the hold."""
        self._log(with_hold=True)
        sup = self._sup()
        sup._human_hold_intake_pass()
        self.assertTrue(self._held())
        hold_id = self._row(self.TID).get('hold_id')
        self.assertTrue(hold_id)
        # The line goes; later passes and a restart still see the row.
        self._log(with_hold=False)
        sup._human_hold_intake_pass()
        self.assertTrue(self._held())
        again = self._sup()
        again._human_hold_intake_pass()
        row = self._row(self.TID)
        self.assertEqual((row.get('held'), row.get('hold_kind'),
                          row.get('hold_id')), (1, 'human', hold_id))
        self.assertTrue(self._held())
        # One comment and one notice, from the first intake only.
        self.assertEqual([k for k, _ in self.human], ['comment', 'notify'])

    def test_t38_residual_a_hold_line_deleted_before_intake_is_never_seen(self):
        """Pins an accepted residual (design D6), not desired behaviour: a
        `META|human-hold` line deleted before fleetd's intake reads it
        creates no hold, no comment and no notice. If this starts failing
        because the hold is now seen, the residual is closed: update D6."""
        self._log(with_hold=True)
        self._log(with_hold=False)   # deleted before any intake pass
        sup = self._sup()
        sup._human_hold_intake_pass()
        self.assertFalse(self._held())
        self.assertNotEqual(self._row(self.TID).get('held'), 1)
        self.assertEqual(self.human, [])


# ── auto mode: hold rows versus the gate's own rule ───────────────────────
# (auto-mode-no-complexity-hold). A stand-in for `gate-check.sh` in effective
# mode `auto`: an open question holds until a person approves, a policy
# approval that is not recorded holds, anything else passes as policy.
_FAKE_AUTO_GATE_SH = r"""#!/usr/bin/env bash
TID="$1"; LOG="$2"; MODE="$5"
echo "$MODE" >> "$FAKE_GATE_CALLS"
approval=$(cat "$FAKE_APPROVAL" 2>/dev/null)
question=$(cat "$FAKE_QUESTION" 2>/dev/null)
write=$(cat "$FAKE_WRITE" 2>/dev/null)
released() {
  printf '%s\n' '{"seq":99,"tid":"'"$TID"'","ts":"2026-09-23T01:00:00Z","gen":0,"event":"gate-released","data":{"provenance":"'"$1"'"}}' >> "$FAKE_OUTBOX"
}
step=gate
[ "$MODE" != "reapprove" ] || step=reapprove
if [ "$approval" = "human" ]; then
  echo "2026-09-23T01:00:00Z|GATE|$step|done|auto-approved (complex + auto, human, open_human=${question:-0})" >> "$LOG"
  released human
  exit 0
fi
if [ "$MODE" != "reapprove" ] && [ "${question:-0}" != "0" ]; then
  echo "2026-09-23T01:00:00Z|GATE|gate|fail|held: open [needs-human] question(s) ($question) in notes.md ## Open Questions" >> "$LOG"
  exit 1
fi
if [ "$write" = "fails" ]; then
  echo "2026-09-23T01:00:00Z|META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — flow.sh human-approve exit 1" >> "$LOG"
  if [ "$MODE" = "reapprove" ]; then
    echo "2026-09-23T01:00:00Z|GATE|reapprove|fail|held: PLAN_CHANGED_SINCE_APPROVAL" >> "$LOG"
  else
    echo "2026-09-23T01:00:00Z|GATE|gate|fail|held: default" >> "$LOG"
  fi
  exit 1
fi
echo "2026-09-23T01:00:00Z|GATE|$step|done|auto-approved (complex + auto, policy, open_human=0)" >> "$LOG"
released policy
exit 0
"""


class TestAutoModeHoldRows(_IntakeBase):
    """What fleetd does with each approval-type hold when the gate follows
    the `auto` rule: a row never outlives its hold, and an open-question
    row never closes before a person approves."""

    def setUp(self):
        super().setUp()
        self.lib = self.workspace / 'lib'
        self.lib.mkdir()
        (self.lib / 'gate-check.sh').write_text(_FAKE_AUTO_GATE_SH)
        self.calls = self.workspace / 'gate-calls.txt'
        self.files = {name: self.workspace / f'fake-{name}.txt'
                      for name in ('approval', 'question', 'write')}
        self._auto_saved = {k: os.environ.get(k) for k in (
            'CLAUDE_SKILLS_LIB', 'FAKE_GATE_CALLS', 'FAKE_APPROVAL',
            'FAKE_QUESTION', 'FAKE_WRITE', 'FAKE_OUTBOX')}
        os.environ['CLAUDE_SKILLS_LIB'] = str(self.lib)
        os.environ['FAKE_GATE_CALLS'] = str(self.calls)
        for name, path in self.files.items():
            os.environ[f'FAKE_{name.upper()}'] = str(path)
        # The manifest each ticket has (none unless a test sets one).
        self.manifests = {}
        self._real_manifest = gate_hold._read_ticket_manifest
        gate_hold._read_ticket_manifest = (
            lambda tid, lib_dir=None, **k: self.manifests.get(tid))

    def tearDown(self):
        gate_hold._read_ticket_manifest = self._real_manifest
        for k, v in self._auto_saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        super().tearDown()

    def _seed(self, tid, reason, held_msg, step='gate'):
        log = self.workspace / f'{tid}-pipeline.log'
        log.write_text(
            '2026-09-23T00:00:00Z|META|schema|info|1\n'
            '2026-09-23T00:00:00Z|META|autonomy|info|auto\n'
            f'2026-09-23T00:01:00Z|GATE|{step}|fail|held: {held_msg}\n')
        self._append_event(tid, 1, 'gate-held', {'reason': reason})
        os.environ['FAKE_OUTBOX'] = str(
            self.workspace / f'{tid}-outbox.jsonl')
        return log

    def _modes(self):
        return self.calls.read_text().split() if self.calls.exists() else []

    def _held(self, tid):
        return self._row(tid).get('held')

    def test_complex_and_plan_changed_rows_close_on_the_first_probe(self):
        for i, (reason, msg) in enumerate((
                ('complex-ticket', 'complex ticket'),
                ('plan-changed-since-approval',
                 'PLAN_CHANGED_SINCE_APPROVAL'))):
            with self.subTest(reason=reason):
                tid = f'TST-AM{i}'
                log = self._seed(tid, reason, msg)
                sup = self._sup()
                sup._gate_hold_intake_pass()
                self.assertEqual(self._held(tid), 1)
                self.assertEqual(self._row(tid).get('hold_reason'), reason)
                self.calls.write_text('')
                sup._hold_reconcile_pass()
                self.assertEqual(self._modes(), ['entry'])
                self.assertEqual(self._held(tid), 0)
                self.assertIn('|GATE|gate|done|auto-approved (complex + auto,'
                              ' policy, open_human=0)', log.read_text())
                # Not re-created, not probed again.
                sup._gate_hold_intake_pass()
                sup._hold_reconcile_pass()
                self.assertEqual(self._held(tid), 0)
                self.assertEqual(self._modes(), ['entry'])

    def test_open_question_row_one_message_held_until_a_person_approves(self):
        tid = 'TST-AQ1'
        log = self._seed(tid, 'open-human-questions',
                         'open [needs-human] question(s) (1) in notes.md '
                         '## Open Questions')
        self.files['question'].write_text('1')
        sup = self._sup()
        sup._gate_hold_intake_pass()
        row = self._row(tid)
        self.assertEqual((row.get('held'), row.get('hold_kind'),
                          row.get('hold_reason')),
                         (1, 'gate', 'open-human-questions'))
        self.assertEqual(len(self.comments), 1)
        self.assertEqual(self.comments[0][2], 'open-human-questions')
        self.assertEqual(len(self.notifies), 1)
        self.assertEqual(
            self.notifies[0][4],
            'The plan has a question that only a person can answer, so the '
            "ticket waits for a person's approval.")

        # Probed with the entry gate, still held, nothing written, and no
        # second message on a later pass, a restart or a repeated event.
        before = log.read_text()
        for _ in range(3):
            sup._hold_reconcile_pass()
            sup._gate_hold_intake_pass()
        self._append_event(tid, 2, 'gate-held',
                           {'reason': 'open-human-questions'})
        sup = self._sup()
        sup._gate_hold_intake_pass()
        sup._hold_reconcile_pass()
        self.assertEqual(self._modes(), ['entry'] * 4)
        self.assertEqual(self._held(tid), 1)
        self.assertEqual(log.read_text(), before)
        self.assertEqual((len(self.comments), len(self.notifies)), (1, 1))

        # The question answered in notes.md is not an approval: the gate's
        # rule decides, and here it passes as policy only once no question
        # is open. A person's approval releases it with the question open.
        self.files['approval'].write_text('human')
        sup._hold_reconcile_pass()
        self.assertEqual(self._held(tid), 0)
        self.assertIn('|GATE|gate|done|auto-approved (complex + auto, human',
                      log.read_text())
        self.assertEqual((len(self.comments), len(self.notifies)), (1, 1))

    def test_an_older_complex_hold_does_not_hide_the_open_question(self):
        """The latest approval-type record names the row's reason."""
        tid = 'TST-AQ2'
        self._seed(tid, 'complex-ticket', 'complex ticket')
        self._append_event(tid, 2, 'gate-held',
                           {'reason': 'open-human-questions'})
        self._sup()._gate_hold_intake_pass()
        self.assertEqual(self._row(tid).get('hold_reason'),
                         'open-human-questions')
        self.assertEqual(self.comments[0][2], 'open-human-questions')

    def test_failed_policy_write_row_closes_when_the_write_takes(self):
        for tid, reason, msg, step, mode in (
                ('TST-AW1', 'default-fallback', 'default', 'gate', 'entry'),
                ('TST-AW2', 'reapprove-plan-changed',
                 'PLAN_CHANGED_SINCE_APPROVAL', 'reapprove', 'reapprove')):
            with self.subTest(reason=reason):
                log = self._seed(tid, reason, msg, step=step)
                self.files['write'].write_text('fails')
                self.calls.write_text('')
                sup = self._sup()
                sup._gate_hold_intake_pass()
                self.assertEqual(self._row(tid).get('hold_reason'), reason)
                before = log.read_text()
                sup._hold_reconcile_pass()
                sup._hold_reconcile_pass()
                self.assertEqual(self._modes(), [mode, mode])
                self.assertEqual(self._held(tid), 1)
                self.assertEqual(log.read_text(), before)
                self.files['write'].write_text('ok')
                sup._hold_reconcile_pass()
                self.assertEqual(self._modes(), [mode] * 3)
                self.assertEqual(self._held(tid), 0)
                self.assertIn(f'|GATE|{step}|done|auto-approved',
                              log.read_text())

    def test_row_of_a_ticket_that_moved_on_closes_without_a_probe(self):
        """A person resumed the held ticket by hand and its own run passed
        the gate. The row closes; the gate is not run again, because in
        `auto` a passing entry probe writes a policy approval."""
        for tid, reason, msg, step in (
                ('TST-MO1', 'complex-ticket', 'complex ticket', 'gate'),
                ('TST-MO2', 'open-human-questions',
                 'open [needs-human] question(s) (1)', 'gate'),
                ('TST-MO3', 'reapprove-plan-changed',
                 'PLAN_CHANGED_SINCE_APPROVAL', 'reapprove')):
            with self.subTest(reason=reason):
                log = self._seed(tid, reason, msg, step=step)
                self.files['question'].write_text('1')
                self.calls.write_text('')
                sup = self._sup()
                sup._gate_hold_intake_pass()
                self.assertEqual(self._held(tid), 1)
                # A fixed clock: a row of an earlier subtest that the
                # intake pass makes again is then also after its pass line.
                now = '2099-01-01T00:00:00Z'
                real_now = gate_hold._iso_now
                gate_hold._iso_now = lambda: now
                self.addCleanup(setattr, gate_hold, '_iso_now', real_now)
                with open(log, 'a') as fh:
                    fh.write(f'{now}|GATE|{step}|done|auto-approved\n'
                             f'{now}|IMPLEMENT|implement|done|Smooth\n')
                before = log.read_text()
                # The manifest agrees: a person approved after the hold and
                # the ticket has moved on to Review.
                self.manifests[tid] = {
                    'stage': 'Review',
                    'last_approval': {'provenance': 'human', 'at': now}}
                sup._hold_reconcile_pass()
                self.assertEqual(self._modes(), [])
                self.assertEqual(self._held(tid), 0)
                self.assertEqual(log.read_text(), before)

    def test_appended_pass_line_alone_does_not_close_the_row(self):
        """An agent can append `GATE|gate|done`. With no approval in the
        manifest the probe decides, and an open question keeps the hold."""
        tid = 'TST-FG1'
        log = self._seed(tid, 'open-human-questions',
                         'open [needs-human] question(s) (1)')
        self.files['question'].write_text('1')
        self.calls.write_text('')
        sup = self._sup()
        sup._gate_hold_intake_pass()
        now = '2099-01-01T00:00:00Z'
        real_now = gate_hold._iso_now
        gate_hold._iso_now = lambda: now
        self.addCleanup(setattr, gate_hold, '_iso_now', real_now)
        with open(log, 'a') as fh:
            fh.write(f'{now}|GATE|gate|done|auto-approved\n')
        before = log.read_text()
        sup._hold_reconcile_pass()
        self.assertEqual(self._modes(), ['entry'])
        self.assertEqual(self._held(tid), 1)
        self.assertEqual(log.read_text(), before)
        # A policy approval does not answer a question for a person either.
        self.manifests[tid] = {
            'stage': 'Ready', 'approved': True,
            'approval_provenance': 'policy',
            'last_approval': {'provenance': 'policy', 'at': now}}
        sup._hold_reconcile_pass()
        self.assertEqual(self._modes(), ['entry', 'entry'])
        self.assertEqual(self._held(tid), 1)


class TestGatePassedSinceHold(GateHoldTestBase):
    """`_gate_passed_since_hold`: only a pass written after the row was
    created, with no later hold line, ends a hold without a probe."""

    HELD_AT = '2026-09-03T10:05:00Z'

    def _write(self, *lines):
        self.log.write_text('\n'.join(lines) + '\n')

    def _passed(self, reapprove=False, held_at=None):
        return gate_hold._gate_passed_since_hold(
            str(self.log), self.HELD_AT if held_at is None else held_at,
            reapprove)

    def test_pass_after_the_hold_was_created(self):
        self._write(HELD_LINE, '2026-09-03T10:06:00Z|GATE|gate|done|x')
        self.assertTrue(self._passed())
        self._write(HELD_LINE, f'{self.HELD_AT}|GATE|gate|done|x')
        self.assertTrue(self._passed())

    def test_pass_before_the_hold_or_a_later_hold_line(self):
        self._write(PASS_LINE, HELD_LINE)
        self.assertFalse(self._passed())
        self._write(HELD_LINE, PASS_LINE)  # stamped before held_at
        self.assertFalse(self._passed())
        self._write('2026-09-03T10:06:00Z|GATE|gate|done|x',
                    '2026-09-03T10:07:00Z|GATE|gate|fail|held: default')
        self.assertFalse(self._passed())

    def test_other_steps_and_missing_facts(self):
        self._write(HELD_LINE, '2026-09-03T10:06:00Z|GATE|reapprove|done|x',
                    '2026-09-03T10:06:00Z|GATE|reconcile|done|clean',
                    '2026-09-03T10:06:00Z|IMPLEMENT|gate|done|x')
        self.assertFalse(self._passed())
        self.assertTrue(self._passed(reapprove=True))
        self._write(HELD_LINE, '2026-09-03T10:06:00Z|GATE|gate|done|x')
        self.assertFalse(self._passed(held_at=''))
        self.assertFalse(gate_hold._gate_passed_since_hold(
            str(self.log) + '.missing', self.HELD_AT))
        self.assertFalse(gate_hold._gate_passed_since_hold('', self.HELD_AT))

    def test_a_pass_line_stamped_in_the_future_is_ignored(self):
        self._write(HELD_LINE, '2026-09-03T10:06:00Z|GATE|gate|done|x')
        self.assertTrue(gate_hold._gate_passed_since_hold(
            str(self.log), self.HELD_AT, now='2026-09-03T10:06:00Z'))
        self.assertFalse(gate_hold._gate_passed_since_hold(
            str(self.log), self.HELD_AT, now='2026-09-03T10:05:59Z'))
        # Against the real clock too.
        self._write(HELD_LINE, '2999-01-01T00:00:00Z|GATE|gate|done|x')
        self.assertFalse(self._passed())
        # A future pass does not hide a real hold line, nor replace a real
        # pass that came before it.
        self._write('2026-09-03T10:06:00Z|GATE|gate|done|x',
                    '2999-01-01T00:00:00Z|GATE|gate|done|x')
        self.assertTrue(self._passed())

    # ── the manifest must agree (an agent can append the pass line) ────────

    PASS_AFTER = '2026-09-03T10:06:00Z|GATE|gate|done|x'
    APPROVED_AT = '2026-09-03T10:05:30Z'

    def _manifest(self, provenance='human', stage='Ready', at=None,
                  approved=True):
        m = {'stage': stage,
             'last_approval': {'provenance': provenance,
                               'at': at or self.APPROVED_AT}}
        if approved:
            m.update(approved=True, approval_provenance=provenance)
        return m

    def _confirms(self, manifest, reason='complex-ticket', log_lines=None):
        self._write(*(log_lines or [HELD_LINE, self.PASS_AFTER]))
        return gate_hold._manifest_confirms_gate_pass(
            'CRE-9', reason, self.HELD_AT, str(self.log),
            lib_dir=TICKET_AUTO_LIB, manifest=manifest)

    def _reconcile_with(self, manifest, reason, lines=None, facts_on=False):
        """reconcile_hold over a log with a pass line; returns (decision,
        probe calls)."""
        self._write(*(lines or [HELD_LINE, self.PASS_AFTER]))
        ran = []

        def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            ran.append(tid)
            return gate_hold.GATE_ENTRY_HELD, [HELD_LINE]

        real = gate_hold._read_ticket_manifest
        gate_hold._read_ticket_manifest = lambda *a, **k: manifest
        try:
            d = gate_hold.reconcile_hold(
                self.table, 'CRE-9',
                {'hold_kind': 'gate', 'hold_id': 'hold:CRE-9:g0:a0',
                 'held_at': self.HELD_AT, 'reconcile_cycle': 1,
                 'hold_reason': reason, 'position': 'STEP_2_5'},
                str(self.log), entry_gate=probe, reapprove_gate=probe,
                lib_dir=TICKET_AUTO_LIB, facts_on=facts_on)
        finally:
            gate_hold._read_ticket_manifest = real
        return d, ran

    def test_shortcut_is_the_caller_s_flag_never_the_environment(self):
        """control-recorded-facts slice 3, S1: a FLEET_CONTROL_FACTS_DIR
        left in fleetd's environment with the flag off changes nothing; the
        shortcut is off only when the supervisor says facts are on."""
        human = self._manifest('human')
        saved = os.environ.get('FLEET_CONTROL_FACTS_DIR')
        os.environ['FLEET_CONTROL_FACTS_DIR'] = '/nonexistent'
        try:
            d, ran = self._reconcile_with(human, 'complex-ticket')
            self.assertEqual(d.action, gate_hold.RELEASE)
            self.assertEqual(ran, [])
        finally:
            if saved is None:
                os.environ.pop('FLEET_CONTROL_FACTS_DIR', None)
            else:
                os.environ['FLEET_CONTROL_FACTS_DIR'] = saved
        d, ran = self._reconcile_with(human, 'complex-ticket', facts_on=True)
        self.assertEqual(d.action, gate_hold.HOLD)
        self.assertEqual(ran, ['CRE-9'])

    def test_forged_pass_line_with_no_manifest_approval_is_probed(self):
        for manifest in (None, {}, {'stage': 'Approve'},
                         {'stage': 'Ready'},
                         {'stage': 'Ready', 'approved': True,
                          'approval_provenance': 'human'},
                         self._manifest(stage='Canceled'),
                         self._manifest(stage='Approve'),
                         # Approved before this hold was created.
                         self._manifest(at='2026-09-03T10:04:59Z'),
                         # Stamped in the future.
                         self._manifest(at='2999-01-01T00:00:00Z'),
                         self._manifest(provenance='agent'),
                         # Review with no record of any approval.
                         {'stage': 'Review'}):
            with self.subTest(manifest=manifest):
                before_lines = [HELD_LINE, self.PASS_AFTER]
                d, ran = self._reconcile_with(manifest, 'complex-ticket')
                self.assertEqual(d.action, gate_hold.HOLD)
                self.assertEqual(ran, ['CRE-9'])
                self.assertEqual(self._log_lines(), before_lines)

    def test_forged_pass_line_with_a_policy_approval_on_a_person_hold(self):
        auto = '2026-09-03T09:00:01Z|META|autonomy|info|auto'
        for reason in ('open-human-questions', 'manual-mode',
                       'default-fallback', 'reapprove-needs-human',
                       'reapprove-plan-changed', ''):
            with self.subTest(reason=reason):
                step = 'reapprove' if reason.startswith('reapprove') else 'gate'
                d, ran = self._reconcile_with(
                    self._manifest('policy'), reason,
                    [auto, HELD_LINE,
                     f'2026-09-03T10:06:00Z|GATE|{step}|done|x'])
                self.assertNotEqual(d.action, gate_hold.RELEASE)
                self.assertEqual(ran, ['CRE-9'])

    def test_policy_approval_confirms_only_a_policy_hold_in_auto(self):
        auto = '2026-09-03T09:00:01Z|META|autonomy|info|auto'
        lines = [auto, HELD_LINE, self.PASS_AFTER]
        policy = self._manifest('policy')
        for reason in ('complex-ticket', 'plan-changed-since-approval'):
            self.assertTrue(self._confirms(policy, reason, lines))
        # No recorded mode, semi-auto, or a stricter line before an
        # appended `auto`: a person is needed.
        self.assertFalse(self._confirms(policy))
        for mode_lines in (
                ['2026-09-03T09:00:01Z|META|autonomy|info|semi-auto'],
                ['2026-09-03T09:00:01Z|META|autonomy|info|manual', auto]):
            self.assertFalse(self._confirms(
                policy, 'complex-ticket',
                mode_lines + [HELD_LINE, self.PASS_AFTER]))
        # A person's approval confirms in every mode and for every reason.
        for reason in ('complex-ticket', 'open-human-questions',
                       'manual-mode', 'reapprove-needs-human'):
            self.assertTrue(self._confirms(self._manifest('human'), reason))

    def test_a_ticket_past_ready_is_confirmed_by_its_last_approval(self):
        for stage in ('Review', 'UAT', 'Done'):
            self.assertTrue(self._confirms(
                self._manifest('human', stage=stage, approved=False),
                'open-human-questions'))
            self.assertFalse(self._confirms(
                self._manifest('policy', stage=stage, approved=False),
                'open-human-questions'))
        # At Ready the cleared approval is no approval.
        self.assertFalse(self._confirms(
            self._manifest('human', approved=False)))

    def test_genuine_pass_releases_without_a_probe_real_manifest(self):
        """The manifest is read through the real manifest-read.sh."""
        root = Path(self.tmp) / 'root'
        init = root / '.ticket-auto' / 'initiatives'
        (init / '_index').mkdir(parents=True)
        (init / '_index' / 'CRE-9.initiative').write_text('_adhoc\n')
        mdir = init / '_adhoc' / 'tickets' / 'CRE-9' / 'planner'
        mdir.mkdir(parents=True)
        manifest = mdir / 'manifest.json'
        manifest.write_text(json.dumps(
            self._manifest('human', stage='Review', approved=False)))
        self._write(HELD_LINE, self.PASS_AFTER)
        ran = []

        def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            ran.append(tid)
            return gate_hold.GATE_ENTRY_HELD, [HELD_LINE]

        row = {'hold_kind': 'gate', 'hold_id': 'hold:CRE-9:g0:a0',
               'held_at': self.HELD_AT, 'reconcile_cycle': 1,
               'hold_reason': 'open-human-questions',
               'position': 'STEP_2_5'}
        saved = os.environ.get('REPOS_ROOT')
        os.environ['REPOS_ROOT'] = str(root)
        try:
            before = manifest.read_text()
            d = gate_hold.reconcile_hold(
                self.table, 'CRE-9', row, str(self.log), entry_gate=probe,
                lib_dir=TICKET_AUTO_LIB)
            self.assertEqual(d.action, gate_hold.RELEASE)
            self.assertEqual(ran, [])
            self.assertEqual(manifest.read_text(), before)
            self.assertEqual(sorted(p.name for p in mdir.iterdir()),
                             ['manifest.json'])
            # The same log with no approval on record: the probe decides.
            manifest.write_text(json.dumps({'stage': 'Approve'}))
            d = gate_hold.reconcile_hold(
                self.table, 'CRE-9', row, str(self.log), entry_gate=probe,
                lib_dir=TICKET_AUTO_LIB)
            self.assertEqual(d.action, gate_hold.HOLD)
            self.assertEqual(ran, ['CRE-9'])
            # Unparseable manifest, or no REPOS_ROOT: no fact, no release.
            manifest.write_text('{not json')
            self.assertIsNone(gate_hold._read_ticket_manifest(
                'CRE-9', TICKET_AUTO_LIB))
            os.environ.pop('REPOS_ROOT')
            self.assertIsNone(gate_hold._read_ticket_manifest(
                'CRE-9', TICKET_AUTO_LIB))
        finally:
            if saved is None:
                os.environ.pop('REPOS_ROOT', None)
            else:
                os.environ['REPOS_ROOT'] = saved

    def test_reconcile_releases_without_running_the_probe(self):
        self._write(HELD_LINE, '2026-09-03T10:06:00Z|GATE|gate|done|x')
        ran = []

        def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            ran.append(tid)
            return gate_hold.GATE_ENTRY_HELD, [HELD_LINE]

        real = gate_hold._read_ticket_manifest
        gate_hold._read_ticket_manifest = (
            lambda *a, **k: self._manifest('human'))
        self.addCleanup(setattr, gate_hold, '_read_ticket_manifest', real)
        before = self.log.read_text()
        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9',
            {'hold_kind': 'gate', 'hold_id': 'hold:CRE-9:g0:a0',
             'held_at': self.HELD_AT, 'reconcile_cycle': 1,
             'hold_reason': 'complex-ticket', 'position': 'STEP_2_5'},
            str(self.log), entry_gate=probe)
        self.assertEqual(d.action, gate_hold.RELEASE)
        self.assertEqual((d.cycle, d.position, d.hold_id),
                         (1, 'STEP_2_5', 'hold:CRE-9:g0:a0'))
        self.assertEqual(ran, [])
        self.assertEqual(self.log.read_text(), before)
        # Without the pass line the probe decides, as before.
        self._write(HELD_LINE)
        d = gate_hold.reconcile_hold(
            self.table, 'CRE-9',
            {'hold_kind': 'gate', 'held_at': self.HELD_AT},
            str(self.log), entry_gate=probe)
        self.assertEqual(d.action, gate_hold.HOLD)
        self.assertEqual(ran, ['CRE-9'])


_STUB_CURL = r"""#!/usr/bin/env bash
prev=""
for arg in "$@"; do
  [ "$prev" = "-d" ] && printf '%s\n' "$arg" >>"$FAKE_CURL_LOG"
  prev="$arg"
done
printf '{"ok": true, "ts": "1700000000.000100"}'
"""


class TestGateHoldNotifySharedSidecar(unittest.TestCase):
    """The real `fleet_notify_gate_held`: fleetd's call sends once, and the
    reconcile path's key for the same outbox record matches, so it does not
    send a second message for the same hold."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix='fleetd-gh-slack-'))
        bindir = self.dir / 'bin'
        bindir.mkdir()
        (bindir / 'curl').write_text(_STUB_CURL)
        (bindir / 'curl').chmod(0o755)
        self.curl_log = self.dir / 'curl.log'
        self._saved = {k: os.environ.get(k) for k in (
            'PATH', 'SLACK_BOT_TOKEN', 'SLACK_CHANNEL', 'FAKE_CURL_LOG',
            'FLEET_PIPELINE_LOG_DIR')}
        os.environ.update({
            'FLEET_PIPELINE_LOG_DIR': str(self.dir),
            'PATH': f"{bindir}:{os.environ.get('PATH', '')}",
            'SLACK_BOT_TOKEN': 'xoxb-test', 'SLACK_CHANNEL': '#t',
            'FAKE_CURL_LOG': str(self.curl_log)})
        (self.dir / 'TST-S1-outbox.jsonl').write_text(
            'not json\n' + json.dumps({
                'seq': 4, 'tid': 'TST-S1', 'ts': '2026-09-23T00:01:00Z',
                'event': 'gate-held',
                'data': {'reason': 'reapprove-needs-human'}}) + '\n')

    def tearDown(self):
        for k, v in self._saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.dir, ignore_errors=True)

    def _sends(self):
        if not self.curl_log.exists():
            return []
        return self.curl_log.read_text().splitlines()

    def _reconcile_key(self, tid):
        """The key fleet-reconcile.sh derives for `tid` (same function)."""
        import subprocess
        proc = subprocess.run(
            ['bash', '-c',
             'source "$1/fleet-notify.sh"; '
             'fleet_gate_held_key "$3" "$2/$3-pipeline.log"',
             '_', str(FLEET_LIB), str(self.dir), tid],
            capture_output=True, text=True, timeout=30)
        return proc.stdout

    def _reconcile_notify(self, tid):
        """What fleet-reconcile.sh runs for a `held: gate` outcome."""
        import subprocess
        subprocess.run(
            ['bash', '-c',
             'source "$1/fleet-notify.sh"; '
             'key=$(fleet_gate_held_key "$3" "$2/$3-pipeline.log"); '
             'fleet_notify_gate_held "$3" "$2" "$key"',
             '_', str(FLEET_LIB), str(self.dir), tid],
            capture_output=True, text=True, timeout=30)

    def test_one_message_per_hold_across_both_callers(self):
        from fleetd import supervisor
        why = gate_hold.GATE_HOLD_REASON_TEXT['reapprove-needs-human']
        for _ in range(2):
            supervisor._notify_gate_held(
                FLEET_LIB, self.dir, 'TST-S1', 'hold:TST-S1:g0:a0', why)
        sends = self._sends()
        self.assertEqual(len(sends), 1)
        text = json.loads(sends[0])['text']
        self.assertIn(why, text)
        self.assertIn(APPROVE_CMD.format(tid='TST-S1'), text)

        # The reconcile path: the same key from the outbox, so no second send.
        self.assertEqual(self._reconcile_key('TST-S1'),
                         '4@2026-09-23T00:01:00Z')
        self._reconcile_notify('TST-S1')
        self.assertEqual(len(self._sends()), 1)

    def test_no_outbox_both_callers_send_one_message(self):
        """No outbox file: both sides key on the `held: gate` outcome
        line's timestamp, whichever fires first."""
        from fleetd import supervisor
        (self.dir / 'TST-S2-pipeline.log').write_text(
            '2026-09-23T00:00:00Z|META|schema|info|1\n'
            '2026-09-23T00:02:00Z|META|outcome|info|held: gate\n')
        self.assertEqual(self._reconcile_key('TST-S2'),
                         '2026-09-23T00:02:00Z')
        # Reconcile first, then fleetd.
        self._reconcile_notify('TST-S2')
        supervisor._notify_gate_held(
            FLEET_LIB, self.dir, 'TST-S2', 'hold:TST-S2:g0:a0', 'why')
        self.assertEqual(len(self._sends()), 1)
        # fleetd first, then reconcile, for a second ticket.
        (self.dir / 'TST-S3-pipeline.log').write_text(
            '2026-09-23T00:03:00Z|META|outcome|info|held: gate\n')
        supervisor._notify_gate_held(
            FLEET_LIB, self.dir, 'TST-S3', 'hold:TST-S3:g0:a0', 'why')
        self._reconcile_notify('TST-S3')
        self.assertEqual(len(self._sends()), 2)

    def test_no_outbox_and_no_outcome_line_falls_back_to_hold_id(self):
        import hashlib
        from fleetd import supervisor
        self.assertEqual(self._reconcile_key('TST-S4'), '')
        for _ in range(2):
            supervisor._notify_gate_held(
                FLEET_LIB, self.dir, 'TST-S4', 'hold:TST-S4:g0:a0', 'why')
        self.assertEqual(len(self._sends()), 1)
        sidecar = json.loads(
            (self.dir / 'TST-S4-gate-held-notify.json').read_text())
        self.assertEqual(
            sidecar['key'],
            hashlib.sha256(b'hold:hold:TST-S4:g0:a0').hexdigest())


class TestGateHoldOneKeyPerHold(TestGateHoldNotifySharedSidecar):
    """Follow-up to #847: a phase-dispatch hold announced with no outbox
    record and no outcome line is keyed `hold:{hold_id}`. A `held: gate`
    line (and a `gate-held` record) written later for the same hold, e.g.
    by a person running the router by hand, moves the key. The sidecar
    records the hold the message was for, so the same open hold still gets
    exactly one Slack message, whichever caller runs first."""

    HELD_LINE = '2026-09-23T00:05:00Z|META|outcome|info|held: gate\n'

    def _create(self, tid, cycle=0):
        """The real phase-dispatch creator, real store, real notify; only
        the tracker comment is stubbed."""
        from unittest import mock
        from fleetd import supervisor
        with mock.patch.object(gate_hold, 'post_gate_hold_comment',
                               return_value=True):
            return supervisor._create_phase_dispatch_hold(
                str(self.dir), tid, 0, cycle,
                reason='gate held for approval', fleet_lib_dir=FLEET_LIB)

    def _write_manual_run(self, tid, seq=1):
        """What a hand-run router leaves behind: the outcome line and a
        `gate-held` outbox record."""
        with open(self.dir / f'{tid}-pipeline.log', 'a') as f:
            f.write(self.HELD_LINE)
        with open(self.dir / f'{tid}-outbox.jsonl', 'a') as f:
            f.write(json.dumps({
                'seq': seq, 'tid': tid, 'ts': '2026-09-23T00:05:00Z',
                'event': 'gate-held',
                'data': {'reason': 'complex-ticket'}}) + '\n')

    def _release(self, tid, hold_id):
        from fleetd import supervisor
        self.assertEqual(
            supervisor._store_release_hold(str(self.dir), tid, hold_id), 1)

    def test_phase_dispatch_first_then_outcome_line_then_reconcile(self):
        hold_id = self._create('TST-K1')
        self.assertTrue(hold_id)
        self.assertEqual(len(self._sends()), 1)
        sidecar = json.loads(
            (self.dir / 'TST-K1-gate-held-notify.json').read_text())
        self.assertEqual(sidecar['hold_id'], hold_id)
        # Only the outcome line appears (no outbox record).
        (self.dir / 'TST-K1-pipeline.log').write_text(self.HELD_LINE)
        self.assertEqual(self._reconcile_key('TST-K1'),
                         '2026-09-23T00:05:00Z')
        self._reconcile_notify('TST-K1')
        self.assertEqual(len(self._sends()), 1)
        # Then an outbox record too: the key moves again, still one.
        self._write_manual_run('TST-K1', seq=2)
        self._reconcile_notify('TST-K1')
        self.assertEqual(len(self._sends()), 1)

    def test_reconcile_first_then_phase_dispatch(self):
        (self.dir / 'TST-K2-pipeline.log').write_text(self.HELD_LINE)
        self._reconcile_notify('TST-K2')
        self.assertEqual(len(self._sends()), 1)
        self._create('TST-K2')
        self.assertEqual(len(self._sends()), 1)
        # A later `gate-held` record for the same open hold: still one.
        self._write_manual_run('TST-K2', seq=1)
        self._reconcile_notify('TST-K2')
        self.assertEqual(len(self._sends()), 1)

    def test_a_new_hold_after_release_is_announced_again(self):
        hold_id = self._create('TST-K3')
        self._write_manual_run('TST-K3')
        self._reconcile_notify('TST-K3')
        self.assertEqual(len(self._sends()), 1)
        self._release('TST-K3', hold_id)
        # Released, then held again by a later router run: a new hold.
        with open(self.dir / 'TST-K3-pipeline.log', 'a') as f:
            f.write('2026-09-24T00:00:00Z|META|outcome|info|held: gate\n')
        with open(self.dir / 'TST-K3-outbox.jsonl', 'a') as f:
            f.write(json.dumps({
                'seq': 9, 'tid': 'TST-K3', 'ts': '2026-09-24T00:00:00Z',
                'event': 'gate-held', 'data': {}}) + '\n')
        self._reconcile_notify('TST-K3')
        self.assertEqual(len(self._sends()), 2)
        # And the next fleetd-created hold is announced once more.
        self._create('TST-K3', cycle=1)
        self.assertEqual(len(self._sends()), 2)

    def test_store_disabled_falls_back_to_the_key(self):
        """No store to prove the hold is still open: the key decides, so
        a moved key sends again (the pre-fix behaviour, never silent)."""
        self._create('TST-K4')
        os.environ['FLEET_STORE_ENABLE'] = 'false'
        try:
            (self.dir / 'TST-K4-pipeline.log').write_text(self.HELD_LINE)
            self._reconcile_notify('TST-K4')
        finally:
            os.environ.pop('FLEET_STORE_ENABLE', None)
        self.assertEqual(len(self._sends()), 2)


class TestPhaseDispatchGateHoldNotify(_IntakeBase):
    """A gate row created by phase dispatch (`_create_phase_dispatch_hold`)
    is announced once through the same helper as the intake, and the two
    paths never announce one hold twice."""

    def _create(self, tid, cycle=0, lib=FLEET_LIB):
        return self.supervisor_mod._create_phase_dispatch_hold(
            str(self.workspace), tid, 0, cycle,
            reason='gate held for approval', fleet_lib_dir=lib)

    def test_phase_dispatch_hold_comments_and_notifies_once(self):
        self._seed_gate('TST-P1', 'complex-ticket')
        hold_id = self._create('TST-P1')
        self.assertEqual(self._row('TST-P1').get('hold_id'), hold_id)
        self.assertEqual(self.comments,
                         [('TST-P1', hold_id, 'complex-ticket')])
        self.assertEqual(len(self.notifies), 1)
        _lib, _sd, tid, nhold_id, why = self.notifies[0]
        self.assertEqual((tid, nhold_id), ('TST-P1', hold_id))
        self.assertEqual(why,
                         gate_hold.GATE_HOLD_REASON_TEXT['complex-ticket'])
        # A retried creation call is a no-op.
        self._create('TST-P1')
        self.assertEqual((len(self.comments), len(self.notifies)), (1, 1))

    def test_phase_dispatch_row_then_intake_pass_still_one(self):
        self._seed_gate('TST-P2', 'manual-mode')
        self._create('TST-P2')
        self._sup()._gate_hold_intake_pass()
        self._sup()._gate_hold_intake_pass()
        self.assertEqual((len(self.comments), len(self.notifies)), (1, 1))

    def test_intake_row_then_phase_dispatch_still_one(self):
        self._seed_gate('TST-P3', 'complex-ticket')
        self._sup()._gate_hold_intake_pass()
        self._create('TST-P3')
        self.assertEqual((len(self.comments), len(self.notifies)), (1, 1))

    def test_no_outbox_record_uses_the_row_reason(self):
        (self.workspace / 'TST-P4-pipeline.log').write_text(
            '2026-09-23T00:00:00Z|META|schema|info|1\n')
        hold_id = self._create('TST-P4')
        self.assertEqual(self.comments,
                         [('TST-P4', hold_id, 'gate held for approval')])
        self.assertEqual(self.notifies[0][4],
                         gate_hold.gate_hold_reason_text('x-unknown'))

    def test_flag_off_creates_row_but_posts_nothing(self):
        os.environ['FLEET_GATE_HOLD_NOTIFY'] = 'false'
        self._seed_gate('TST-P5', 'complex-ticket')
        self._create('TST-P5')
        self.assertEqual(self._row('TST-P5').get('held'), 1)
        self.assertEqual((self.comments, self.notifies), ([], []))

    def test_no_lib_dir_posts_nothing(self):
        self._seed_gate('TST-P6', 'complex-ticket')
        self._create('TST-P6', lib=None)
        self.assertEqual(self._row('TST-P6').get('held'), 1)
        self.assertEqual((self.comments, self.notifies), ([], []))

    def test_next_hold_decision_passes_the_lib_dir(self):
        from unittest import mock
        from fleetd import phase_dispatch as phase_mod
        sup = self._sup()
        decision = phase_mod.NextStep(
            phase_mod.NEXT_HOLD, '', None, '', 'gate', 'STEP_3_5',
            'gate held for approval')
        with mock.patch.object(self.supervisor_mod,
                               '_create_phase_dispatch_hold',
                               return_value='h') as create:
            sup._act_on_next_step_locked(
                'TST-P7', decision, None, '', '', '', 'r', {})
        self.assertEqual(create.call_args.kwargs.get('fleet_lib_dir'),
                         sup._fleet_lib_dir)


# ── one-approval-action: the question in the announcement ─────────────────

AXES_LINE = (
    '2026-09-23T00:00:30Z|META|complexity-axes|info|'
    '{"class":"complex","sweep":2,"blast":3,"axes":['
    '{"name":"multi-service","weight":2},{"name":"blast-radius","weight":3}],'
    '"source":"blast-escalation"}\n')
AXES_SENTENCE = 'Complex because of: multi-service (2), blast-radius (3).'
RISK_SENTENCE = 'Approving also acknowledges the recorded Regression Risk.'
HOLD_QUESTION_SH = (REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
                    / 'hold-question.sh')


def _sh_commands(text):
    """Every `*.sh` path in `text`."""
    import re
    return re.findall(r'[A-Za-z0-9_./~-]*\.sh', text)


class TestHoldQuestion(unittest.TestCase):
    """gate_hold.hold_question: one line from hold-question.sh, or ''."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix='fleetd-gh-question-'))
        self.log = self.dir / 'TST-Q1-pipeline.log'
        self.log.write_text(AXES_LINE + HELD_LINE + '\n')
        self.stub_lib = self.dir / 'lib'
        self.stub_lib.mkdir()

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def _stub(self, body):
        (self.stub_lib / 'hold-question.sh').write_text(
            '#!/usr/bin/env bash\n' + body)
        return self.stub_lib

    def test_real_script_names_the_axes(self):
        self.assertEqual(
            gate_hold.hold_question('TST-Q1', 'complex-ticket', self.log),
            AXES_SENTENCE)

    def test_other_reasons_and_no_axes_line_give_nothing(self):
        for reason in ('manual-mode', 'reapprove-needs-human', '', None):
            self.assertEqual(
                gate_hold.hold_question('TST-Q1', reason, self.log), '')
        self.log.write_text(HELD_LINE + '\n')
        self.assertEqual(
            gate_hold.hold_question('TST-Q1', 'complex-ticket', self.log), '')
        self.assertEqual(gate_hold.hold_question(
            'TST-Q1', 'complex-ticket', self.dir / 'missing.log'), '')

    def test_outstanding_risk_adds_the_acknowledgement_sentence(self):
        root = Path(os.environ['REPOS_ROOT']) / '.ticket-auto' / 'initiatives'
        mdir = root / 'INIT-Q' / 'tickets' / 'TST-Q1' / 'planner'
        mdir.mkdir(parents=True)
        (root / '_index').mkdir(exist_ok=True)
        (root / '_index' / 'TST-Q1.initiative').write_text('INIT-Q\n')
        manifest = mdir / 'manifest.json'
        manifest.write_text(json.dumps({
            'stage': 'Approve',
            'regression_risks': [{'risk': 'a' * 64, 'plain': True,
                                  'recorded_at': '2026-09-23T00:00:00Z',
                                  'body': '- src/A.java'}]}))
        before = manifest.read_bytes()
        try:
            self.assertEqual(
                gate_hold.hold_question('TST-Q1', 'complex-ticket', self.log),
                f'{AXES_SENTENCE} {RISK_SENTENCE}')
            self.assertEqual(
                gate_hold.hold_question('TST-Q1', 'manual-mode', self.log),
                RISK_SENTENCE)
            self.assertEqual(manifest.read_bytes(), before)
            # No manifest: nothing said, none created.
            manifest.unlink()
            self.assertEqual(
                gate_hold.hold_question('TST-Q1', 'manual-mode', self.log),
                '')
            self.assertFalse(manifest.exists())
        finally:
            shutil.rmtree(root / 'INIT-Q', ignore_errors=True)
            (root / '_index' / 'TST-Q1.initiative').unlink()

    def test_auto_mode_asks_for_no_acknowledgement(self):
        """auto-mode-no-complexity-hold D5: in `auto` a risk is recorded,
        never gated, so the question never names an acknowledgement."""
        root = Path(os.environ['REPOS_ROOT']) / '.ticket-auto' / 'initiatives'
        mdir = root / 'INIT-Q' / 'tickets' / 'TST-Q1' / 'planner'
        mdir.mkdir(parents=True)
        (root / '_index').mkdir(exist_ok=True)
        (root / '_index' / 'TST-Q1.initiative').write_text('INIT-Q\n')
        (mdir / 'manifest.json').write_text(json.dumps({
            'stage': 'Approve',
            'regression_risks': [{'risk': 'a' * 64, 'plain': True,
                                  'recorded_at': '2026-09-23T00:00:00Z',
                                  'body': '- src/A.java'}]}))

        def ask(mode, reason):
            mode_line = (f'2026-09-23T00:00:10Z|META|autonomy|info|{mode}\n'
                         if mode else '')
            self.log.write_text(mode_line + AXES_LINE + HELD_LINE + '\n')
            return gate_hold.hold_question('TST-Q1', reason, self.log)

        try:
            for reason in ('open-human-questions', 'default-fallback',
                           'plan-changed-since-approval', 'manual-mode'):
                with self.subTest(reason=reason):
                    self.assertEqual(ask('auto', reason), '')
                    self.assertEqual(ask('semi-auto', reason), RISK_SENTENCE)
                    self.assertEqual(ask('manual', reason), RISK_SENTENCE)
                    # No mode line: the mode cannot be read, text as before.
                    self.assertEqual(ask('', reason), RISK_SENTENCE)
            self.assertEqual(ask('auto', 'complex-ticket'), AXES_SENTENCE)
            self.assertEqual(ask('semi-auto', 'complex-ticket'),
                             f'{AXES_SENTENCE} {RISK_SENTENCE}')
        finally:
            shutil.rmtree(root / 'INIT-Q', ignore_errors=True)
            (root / '_index' / 'TST-Q1.initiative').unlink()

    def test_missing_script_gives_nothing(self):
        self.assertEqual(gate_hold.hold_question(
            'TST-Q1', 'complex-ticket', self.log, lib_dir=self.stub_lib), '')
        self.assertEqual(gate_hold.hold_question(
            'TST-Q1', 'complex-ticket', self.log,
            lib_dir=self.dir / 'nope'), '')

    def test_non_zero_exit_gives_nothing(self):
        lib = self._stub(f'echo "{AXES_SENTENCE}"\nexit 3\n')
        self.assertEqual(gate_hold.hold_question(
            'TST-Q1', 'complex-ticket', self.log, lib_dir=lib), '')

    def test_timeout_gives_nothing(self):
        lib = self._stub(f'sleep 5\necho "{AXES_SENTENCE}"\n')
        self.assertEqual(gate_hold.hold_question(
            'TST-Q1', 'complex-ticket', self.log, lib_dir=lib,
            timeout=0.3), '')

    def test_empty_or_unexpected_output_gives_nothing(self):
        for body in ('exit 0\n',
                     'echo "Approve at <https://example.invalid|here>"\n',
                     "echo 'run `curl x`'\n",
                     'echo "line one."; echo "line two."\n',
                     'printf "%0500d\\n" 0\n'):
            with self.subTest(body=body):
                lib = self._stub(body)
                self.assertEqual(gate_hold.hold_question(
                    'TST-Q1', 'complex-ticket', self.log, lib_dir=lib), '')

    def test_script_gets_a_minimal_environment_and_no_stdin(self):
        seen = self.dir / 'seen'
        lib = self._stub(
            f'env | cut -d= -f1 | sort >"{seen}"\n'
            f'echo "args: $*" >>"{seen}"\n'
            f'[ -t 0 ] || echo "stdin: not a terminal" >>"{seen}"\n'
            'echo "Complex by planner strategy; no risk axis fired."\n')
        saved = {k: os.environ.get(k) for k in (
            'LOG_FILE', 'TAP_LOG', 'HB_LOG_FILE', 'FLEET_GENERATION',
            'FLEET_WORKER_PID', 'LINEAR_API_KEY')}
        os.environ.update({k: 'x' for k in saved})
        try:
            out = gate_hold.hold_question(
                'TST-Q1', 'complex-ticket', self.log, lib_dir=lib)
        finally:
            for k, v in saved.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
        self.assertEqual(
            out, 'Complex by planner strategy; no risk axis fired.')
        lines = seen.read_text().splitlines()
        names = {ln for ln in lines if ':' not in ln}
        allowed = set(gate_hold._HOLD_QUESTION_ENV_KEYS) | {
            'PWD', 'SHLVL', '_', 'OLDPWD'}
        self.assertLessEqual(names, allowed)
        self.assertIn('REPOS_ROOT', names)
        self.assertIn(f'args: text TST-Q1 complex-ticket {self.log}', lines)
        self.assertIn('stdin: not a terminal', lines)

    def test_reason_sentences_match_the_script(self):
        """hold-question.sh carries the same sentences for the router."""
        import subprocess
        for reason in list(gate_hold.GATE_HOLD_REASON_TEXT) + ['other']:
            with self.subTest(reason=reason):
                proc = subprocess.run(
                    ['bash', str(HOLD_QUESTION_SH), 'reason', reason],
                    capture_output=True, text=True, timeout=30)
                self.assertEqual(proc.returncode, 0)
                self.assertEqual(proc.stdout.strip(),
                                 gate_hold.gate_hold_reason_text(reason))


class TestGateHoldCommentQuestion(unittest.TestCase):
    """The comment with and without a question."""

    BEFORE = '\n'.join([
        '🔒 **Pipeline held — waiting for approval** · `hold:TST-9:g0:a0`',
        '',
        '**Why:** This is a complex ticket, so a person must approve the '
        'plan before implementation starts.',
        '',
        'To approve, a person runs this in their own terminal, from the '
        'tickets root:',
        '',
        '```',
        'bash ~/.claude/skills/ticket-approve/approve.sh TST-9',
        '```',
        '',
        'fleetd sees the approval on its next gate check.',
    ])

    def test_no_question_is_the_text_from_before(self):
        for args, kwargs in ((('TST-9', 'hold:TST-9:g0:a0', 'complex-ticket'), {}),
                             (('TST-9', 'hold:TST-9:g0:a0', 'complex-ticket'),
                              {'question': ''})):
            self.assertEqual(
                gate_hold.gate_hold_comment_body(*args, **kwargs),
                self.BEFORE)

    def test_question_follows_the_why_line(self):
        q = f'{AXES_SENTENCE} {RISK_SENTENCE}'
        body = gate_hold.gate_hold_comment_body(
            'TST-9', 'hold:TST-9:g0:a0', 'complex-ticket', question=q)
        lines = body.split('\n')
        why = next(i for i, ln in enumerate(lines)
                   if ln.startswith('**Why:**'))
        self.assertEqual(lines[why + 1:why + 4], ['', q, ''])
        self.assertTrue(lines[why + 4].startswith('To approve'))
        # Without the question lines it is the old text.
        self.assertEqual('\n'.join(lines[:why + 2] + lines[why + 4:]),
                         self.BEFORE)

    def test_exactly_one_command(self):
        for reason in gate_hold.GATE_HOLD_REASON_TEXT:
            body = gate_hold.gate_hold_comment_body(
                'TST-9', 'h', reason,
                question=f'{AXES_SENTENCE} {RISK_SENTENCE}')
            # A hold no approval ends (the no-browser switch) names none.
            want = ([] if reason in gate_hold.NO_APPROVAL_HOLD_REASONS
                    else ['~/.claude/skills/ticket-approve/approve.sh'])
            self.assertEqual(_sh_commands(body), want)
            self.assertNotIn('regression-ack', body)


class TestGateHoldAnnounceQuestion(_IntakeBase):
    """The announce path asks once and hands the same line to both."""

    def setUp(self):
        super().setUp()
        self.kw = []
        gate_hold.post_gate_hold_comment = (
            lambda *a, **k: self.kw.append(('comment', a, k)) or True)
        self.supervisor_mod._notify_gate_held = (
            lambda *a, **k: self.kw.append(('notify', a, k)))

    def _seed_complex(self, tid):
        self._seed_gate(tid, 'complex-ticket')
        log = self.workspace / f'{tid}-pipeline.log'
        log.write_text(AXES_LINE + log.read_text())

    def test_question_reaches_the_comment_and_the_notification(self):
        from unittest import mock
        self._seed_complex('TST-A1')
        real = gate_hold.hold_question
        with mock.patch.object(gate_hold, 'hold_question',
                               side_effect=real) as asked:
            self._sup()._gate_hold_intake_pass()
        self.assertEqual(asked.call_count, 1)
        tid, reason, log_file = asked.call_args.args
        self.assertEqual((tid, reason), ('TST-A1', 'complex-ticket'))
        self.assertEqual(Path(log_file),
                         self.workspace / 'TST-A1-pipeline.log')
        self.assertTrue(Path(log_file).is_absolute())
        (c_kind, c_args, c_kw), (n_kind, n_args, n_kw) = self.kw
        self.assertEqual((c_kind, n_kind), ('comment', 'notify'))
        # Positional arguments are what they were; the question is a keyword.
        self.assertEqual(len(c_args), 3)
        self.assertEqual(len(n_args), 5)
        self.assertEqual(
            n_args[4], gate_hold.GATE_HOLD_REASON_TEXT['complex-ticket'])
        self.assertEqual(c_kw, {'question': AXES_SENTENCE})
        self.assertEqual(n_kw, {'question': AXES_SENTENCE})

    def test_no_question_makes_the_calls_made_before(self):
        from unittest import mock
        self._seed_complex('TST-A2')
        self._seed_gate('TST-A3', 'manual-mode')
        for failure in ({'return_value': ''},
                        {'side_effect': RuntimeError('boom')}):
            self.kw.clear()
            with mock.patch.object(gate_hold, 'hold_question', **failure):
                self._sup()._gate_hold_intake_pass()
            for kind, args, kwargs in self.kw:
                self.assertEqual(kwargs, {})
                self.assertEqual(len(args), 3 if kind == 'comment' else 5)
            # Second loop pass: rows exist, nothing new is announced.
            if 'return_value' in failure:
                self.assertEqual(
                    sorted(k for k, _a, _k in self.kw),
                    ['comment', 'comment', 'notify', 'notify'])
            else:
                self.assertEqual(self.kw, [])

    def test_script_failure_still_announces(self):
        from unittest import mock
        self._seed_complex('TST-A4')
        with mock.patch.object(gate_hold, 'hold_question',
                               side_effect=OSError('gone')):
            self._sup()._gate_hold_intake_pass()
        self.assertEqual([(k, kw) for k, _a, kw in self.kw],
                         [('comment', {}), ('notify', {})])


class TestGateHoldNotifyQuestion(TestGateHoldNotifySharedSidecar):
    """The real notifier: the question follows the reason sentence, the
    message names one command, and no question is the old message."""

    def _text(self, tid, **kwargs):
        from fleetd import supervisor
        before = len(self._sends())
        supervisor._notify_gate_held(
            FLEET_LIB, self.dir, tid, f'hold:{tid}:g0:a0',
            gate_hold.GATE_HOLD_REASON_TEXT['complex-ticket'], **kwargs)
        sends = self._sends()
        self.assertEqual(len(sends), before + 1)
        return json.loads(sends[-1])['text']

    def test_question_is_in_the_message(self):
        why = gate_hold.GATE_HOLD_REASON_TEXT['complex-ticket']
        q = f'{AXES_SENTENCE} {RISK_SENTENCE}'
        text = self._text('TST-S6', question=q)
        self.assertIn(f'{why} {q}', text)
        self.assertEqual(_sh_commands(text),
                         ['~/.claude/skills/ticket-approve/approve.sh'])

    def test_no_question_is_the_old_message(self):
        plain = self._text('TST-S7')
        empty = self._text('TST-S8', question='')
        self.assertEqual(plain.replace('TST-S7', 'X'),
                         empty.replace('TST-S8', 'X'))
        self.assertNotIn('Complex because', plain)

    def test_fleetd_passes_no_log_so_bash_does_not_ask_again(self):
        """A log with an axes line beside the state dir changes nothing
        when fleetd gives no question: only reconcile passes the log."""
        (self.dir / 'TST-S9-pipeline.log').write_text(
            AXES_LINE + '2026-09-23T00:01:00Z|GATE|gate|fail|held: '
            'complex ticket\n')
        self.assertNotIn('Complex because', self._text('TST-S9'))


class TestHoldLookupWithCombinedApproval(unittest.TestCase):
    """`_find_unreleased_gate_hold` and a combined approval.

    `approve.sh` writes, after `human-approved`, one `gate-released` with
    `gate: regression-risk` and `via: approve`. A release closes only a hold
    of its own gate (#945, fixed): until the entry gate runs again and
    writes its own release, the entry hold is still reported, with or
    without the acknowledgement. The focused cases are in
    `test_gate_release_pairing.py`.
    """

    def setUp(self):
        from fleetd import supervisor
        self.supervisor = supervisor
        self.dir = Path(tempfile.mkdtemp(prefix='fleetd-gh-lookup-'))
        self._saved = os.environ.get('FLEET_PIPELINE_LOG_DIR')
        os.environ['FLEET_PIPELINE_LOG_DIR'] = str(self.dir)
        self.seq = 0

    def tearDown(self):
        if self._saved is None:
            os.environ.pop('FLEET_PIPELINE_LOG_DIR', None)
        else:
            os.environ['FLEET_PIPELINE_LOG_DIR'] = self._saved
        shutil.rmtree(self.dir, ignore_errors=True)

    def _emit(self, tid, event, data):
        self.seq += 1
        with open(self.dir / f'{tid}-outbox.jsonl', 'a') as fh:
            fh.write(json.dumps({
                'seq': self.seq, 'tid': tid, 'ts': '2026-09-23T00:01:00Z',
                'gen': 0, 'event': event, 'data': data}) + '\n')

    def _held(self, tid):
        rec = self.supervisor._find_unreleased_gate_hold(self.dir, tid)
        return None if rec is None else rec['seq']

    VIA_APPROVE = {'provenance': 'human', 'gate': 'regression-risk',
                   'risk': 'a' * 64, 'via': 'approve'}
    ENTRY_RELEASE = {'provenance': 'human'}

    def test_only_the_entry_gates_own_release_ends_it(self):
        answers = {}
        for tid, release in (('TST-L1', self.ENTRY_RELEASE),
                             ('TST-L2', self.VIA_APPROVE)):
            self.seq = 0
            got = []
            self._emit(tid, 'gate-held', {'reason': 'complex-ticket'})
            got.append(self._held(tid))
            self._emit(tid, 'human-approved', {'provenance': 'human'})
            got.append(self._held(tid))
            self._emit(tid, 'gate-released', release)
            got.append(self._held(tid))
            answers[tid] = got
        # An approval alone does not end the hold for the lookup; the entry
        # gate's release after it does, the acknowledgement's does not.
        self.assertEqual(answers['TST-L1'], [1, 1, None])
        self.assertEqual(answers['TST-L2'], [1, 1, 1])

    def test_full_sequence_with_both_releases(self):
        """approve.sh's records, then the entry gate's own release when the
        router runs again: held until that release."""
        tid = 'TST-L3'
        self._emit(tid, 'gate-held', {'reason': 'complex-ticket'})
        self._emit(tid, 'human-approved', {'provenance': 'human'})
        self._emit(tid, 'gate-released', self.VIA_APPROVE)
        self.assertEqual(self._held(tid), 1)
        self._emit(tid, 'gate-released', self.ENTRY_RELEASE)
        self.assertIsNone(self._held(tid))

    def test_a_later_hold_is_still_found(self):
        tid = 'TST-L4'
        self._emit(tid, 'gate-held', {'reason': 'complex-ticket'})
        self._emit(tid, 'human-approved', {'provenance': 'human'})
        self._emit(tid, 'gate-released', self.VIA_APPROVE)
        self._emit(tid, 'gate-held',
                   {'reason': 'plan-changed-since-approval'})
        self.assertEqual(self._held(tid), 4)

    def test_via_approve_release_with_no_hold_before_it(self):
        """A simple ticket's records never include an approval-type hold;
        a stray release creates none."""
        tid = 'TST-L5'
        self._emit(tid, 'human-approved', {'provenance': 'human'})
        self._emit(tid, 'gate-released', self.VIA_APPROVE)
        self.assertIsNone(self._held(tid))


if __name__ == '__main__':
    unittest.main()
