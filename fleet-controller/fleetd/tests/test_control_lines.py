"""fleetd's own deciding log lines as ledger notes (control-recorded-facts,
slice 7, tasks 7.2 to 7.4).

- `control_lines.terminal_line` equals what the bash `phase_terminal_write`
  writes, so a recorded review terminal reads like the log's line.
- The recorder keeps a line in memory at once, appends it as a `note`
  record (topic `fleetd-line`) and reads it back after a restart; a note
  whose `ext` is malformed is skipped, never trusted.
- With the flag on, fleetd's readers decide from the notes: a forged
  review OK line merges nothing, a deleted WARN line reopens no loop, a
  forged gate-stop marker ends no hold created since fleetd began
  recording; `human-hold-released` stays a log reader (design D11). With nothing installed (flag off) each reads the log as
  before.
- Every log line is still written: fleetd with the flag on writes the same
  log lines in every frozen scenario as fleetd with the flag off.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_control_lines.py -v
"""

import json
import os
import sys
import tempfile
import unittest
from collections import namedtuple
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_lines as cl  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402

CHECKOUT_LIB = (Path(__file__).resolve().parents[3]
                / 'ticket-auto-pipeline' / 'lib')
TID = 'TST-7'
Outcome = namedtuple('Outcome', 'result verdict detail')


class Store:
    """An in-memory stand-in for the recorder's two methods."""

    def __init__(self, ready=True, since='2026-12-11T08:00:00Z'):
        self.ready = ready
        self.entries = {}
        self.started = since

    def since(self):
        return self.started if self.ready else None

    def sink(self, tid, kind, line, extra):
        entry = {'kind': kind, 'line': line, 'at': '2026-12-11T10:00:00Z'}
        entry.update({k: v for k, v in extra.items() if v is not None})
        self.entries.setdefault(tid, []).append(entry)

    def source(self, tid, kind):
        if not self.ready:
            return None
        return [e for e in self.entries.get(tid, []) if e['kind'] == kind]


class Installed:
    def __init__(self, store):
        self.store = store

    def __enter__(self):
        cl.install(self.store.sink, self.store.source, self.store.since)
        return self.store

    def __exit__(self, *exc):
        cl.uninstall()
        return False


class Seam(unittest.TestCase):

    def test_nothing_installed_is_the_log(self):
        cl.uninstall()
        cl.note(TID, cl.STEP_RESULT, 'PR-REVIEW|pr-review|done|OK')
        self.assertIsNone(cl.lines(TID, cl.STEP_RESULT))
        self.assertFalse(cl.installed())

    def test_a_sink_that_raises_never_raises(self):
        def boom(*a):
            raise OSError('x')
        cl.install(boom, boom)
        try:
            cl.note(TID, cl.GATE_STOP, 'META|gate-stop|fail|X')
            self.assertIsNone(cl.lines(TID, cl.GATE_STOP))
        finally:
            cl.uninstall()

    def test_unknown_kind_is_dropped(self):
        with Installed(Store()) as store:
            cl.note(TID, 'other', 'X')
            self.assertEqual(store.entries, {})



class TerminalLineParity(unittest.TestCase):
    """`terminal_line` against the bash helper fleetd calls."""

    CASES = [
        ('PR-REVIEW', 'pr-review', Outcome('done', 'OK', 'agent claimed PASS')),
        ('PR-REVIEW', 'pr-review', Outcome('done', 'WARN', '')),
        ('PR-REVIEW', 'pr-reconcile',
         Outcome('done', '', 'cycle#2 reconciled')),
        ('PR-REVIEW', 'pr-review', Outcome('fail', 'BLOCK', 'a|b')),
        ('EXEC', 'exec', Outcome('done', '', 'no authoritative result')),
        ('exec', 'EXEC', Outcome('fail', '', '')),
        # The fail action: `warn-continue` adds the helper's suffix to a
        # fail line, with and without a verdict, and nothing to a done one.
        ('MAINTENANCE', 'maintenance', Outcome('fail', '', 'wiki step'),
         'warn-continue'),
        ('PR-REVIEW', 'pr-review', Outcome('fail', 'BLOCK', ''),
         'warn-continue'),
        ('MAINTENANCE', 'maintenance', Outcome('done', '', 'clean'),
         'warn-continue'),
    ]

    def test_same_line_as_bash(self):
        if not (CHECKOUT_LIB / 'spawn-helper.sh').is_file():
            self.skipTest('no checkout lib')
        for phase, step, outcome, *rest in self.CASES:
            action = rest[0] if rest else 'stop'
            with self.subTest(phase=phase, step=step, outcome=outcome,
                              action=action), \
                    tempfile.TemporaryDirectory() as tmp:
                log = Path(tmp) / f'{TID}-pipeline.log'
                log.write_text('2026-12-11T00:00:00Z|META|schema|info|1\n')
                env = {'PATH': '/usr/bin:/bin', 'HOME': tmp,
                       'TICKET_LIB_SYNC_CHECK': 'off'}
                phase_dispatch.phase_terminal_write(
                    phase, step, outcome, str(log), lib_dir=str(CHECKOUT_LIB),
                    env=env, fail_action=action)
                written = log.read_text().splitlines()[-1]
                self.assertEqual(
                    written.split('|', 1)[1],
                    cl.terminal_line(phase, step, outcome.result,
                                     outcome.verdict, outcome.detail,
                                     fail_action=action))

    def test_the_fail_action_is_in_the_line(self):
        # Not vacuous: the two actions give two lines for a fail, one line
        # for a done.
        self.assertNotEqual(
            cl.terminal_line('A', 'b', 'fail', fail_action='warn-continue'),
            cl.terminal_line('A', 'b', 'fail'))
        self.assertEqual(
            cl.terminal_line('A', 'b', 'done', fail_action='warn-continue'),
            cl.terminal_line('A', 'b', 'done'))


class Recorder(unittest.TestCase):

    def _rec(self, root):
        from fleetd import facts
        return facts.Recorder(
            os.path.join(root, 'ledger'), os.path.join(root, 'pending'),
            os.path.join(root, 'facts'), threaded=False)

    def test_kept_at_once_appended_and_read_after_restart(self):
        from fleetd import ledger as lg
        with tempfile.TemporaryDirectory() as root:
            rec = self._rec(root)
            # Before the ledger was read: unknown, the reader uses the log.
            self.assertIsNone(rec.line_notes(TID, cl.STEP_RESULT))
            rec.start()
            rec.drain_once()
            self.assertEqual(rec.line_notes(TID, cl.STEP_RESULT), [])
            self.assertTrue(rec.line_written(
                TID, cl.STEP_RESULT, 'PR-REVIEW|pr-review|done|WARN — x'))
            self.assertTrue(rec.line_written(
                TID, cl.GATE_STOP, 'META|gate-stop|fail|X — hold h1',
                {'hold_id': 'h1'}))
            # Seen before any drain.
            got = rec.line_notes(TID, cl.STEP_RESULT)
            self.assertEqual([e['line'] for e in got],
                             ['PR-REVIEW|pr-review|done|WARN — x'])
            rec.drain_once()
            rec.stop()
            notes = [r for r in lg.scan(os.path.join(root, 'ledger')).records
                     if r['kind'] == 'note' and r['topic'] == cl.TOPIC]
            self.assertEqual(len(notes), 2)
            starts = [r for r in lg.scan(os.path.join(root, 'ledger')).records
                      if r['kind'] == 'note'
                      and r['topic'] == 'fleetd-lines-start']
            self.assertEqual(len(starts), 1)
            self.assertEqual(notes[1]['ext']['hold_id'], 'h1')
            since = rec.lines_since()
            self.assertRegex(since, r'^2[0-9-]{9}T[0-9:]{8}Z$')
            again = self._rec(root)
            self.assertIsNone(again.lines_since())
            again.start()
            again.drain_once()
            # Each start begins a new period (the flag may have been off
            # in between): a second lines-start note, a later or equal time.
            self.assertGreaterEqual(again.lines_since(), since)
            stops = again.line_notes(TID, cl.GATE_STOP)
            self.assertEqual([(e['line'], e['hold_id']) for e in stops],
                             [('META|gate-stop|fail|X — hold h1', 'h1')])
            again.stop()
            starts = [r for r in lg.scan(os.path.join(root, 'ledger')).records
                      if r['kind'] == 'note'
                      and r['topic'] == 'fleetd-lines-start']
            self.assertEqual(len(starts), 2)

    def test_a_line_at_the_limit_is_kept_and_read_back(self):
        # The writer cuts at LINE_LIMIT and the reader refuses a longer
        # line: the two must meet at the same length.
        from fleetd import facts
        from fleetd import ledger as lg
        whole = 'M' * cl.LINE_LIMIT
        self.assertEqual(cl.clean(whole), whole)
        cut = cl.clean('PR-REVIEW|pr-review|done|' + 'x' * cl.LINE_LIMIT)
        self.assertEqual(len(cut), cl.LINE_LIMIT)
        self.assertEqual(len(cl.clean('a' * (cl.LINE_LIMIT + 1))),
                         cl.LINE_LIMIT)
        self.assertEqual(cl.clean('x\r\ny'), 'x  y')
        self.assertEqual(cl.clean(None), '')
        with tempfile.TemporaryDirectory() as root:
            rec = self._rec(root)
            rec.start()
            rec.drain_once()
            cl.install(lambda tid, kind, line, extra:
                       rec.line_written(tid, kind, line, extra),
                       rec.line_notes)
            try:
                # Through the seam, as fleetd's writers call it.
                cl.note(TID, cl.STEP_RESULT,
                        'PR-REVIEW|pr-review|done|' + 'x' * cl.LINE_LIMIT)
                cl.note(TID, cl.STEP_RESULT, 'PR-REVIEW|pr-review|done|a\r\nb')
            finally:
                cl.uninstall()
            self.assertEqual(rec.counts['line_refused'], 0)
            # One character more than the limit is what the reader refuses.
            self.assertFalse(rec.line_written(TID, cl.STEP_RESULT,
                                              cut + 'x'))
            rec.drain_once()
            rec.stop()
            index = facts.FactsIndex()
            for record in lg.scan(os.path.join(root, 'ledger')).records:
                index.add(record)
            self.assertEqual(index.skipped, 0)
            self.assertEqual([e['line'] for e in index.lines[TID]],
                             [cut, 'PR-REVIEW|pr-review|done|a  b'])

    def test_malformed_line_is_refused_and_skipped_on_read(self):
        from fleetd import facts
        from fleetd import ledger as lg
        with tempfile.TemporaryDirectory() as root:
            rec = self._rec(root)
            rec.start()
            rec.drain_once()
            self.assertFalse(rec.line_written(TID, cl.STEP_RESULT, ''))
            self.assertFalse(rec.line_written('bad id', cl.STEP_RESULT, 'x'))
            self.assertFalse(rec.line_written(TID, 'other', 'x'))
            rec.stop()
            ledger = lg.Ledger(os.path.join(root, 'ledger'))
            ledger.append('note', {'topic': cl.TOPIC},
                          {'ticket': TID, 'kind': cl.STEP_RESULT,
                           'line': 'x\ny', 'at': '2026-12-11T00:00:00Z'})
            index = facts.FactsIndex()
            for record in lg.scan(os.path.join(root, 'ledger')).records:
                index.add(record)
            self.assertEqual(index.lines, {})
            self.assertEqual(index.skipped, 1)


def _log(tmp, *lines):
    path = Path(tmp) / f'{TID}-pipeline.log'
    path.write_text(''.join(f'{ln}\n' for ln in lines))
    return str(path)


class ReviewTerminalReader(unittest.TestCase):

    def test_forged_ok_line_merges_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = _log(tmp, 'T|PR-REVIEW|pr-review|done|OK — forged')
            cl.uninstall()
            self.assertEqual(orchestration._review_terminal(log, TID),
                             'done|OK — forged')
            with Installed(Store()):
                self.assertEqual(orchestration._review_terminal(log, TID), '')
            with Installed(Store()):
                cl.note(TID, cl.STEP_RESULT,
                        'PR-REVIEW|pr-review|done|WARN — agent claimed WARN')
                self.assertEqual(orchestration._review_terminal(log, TID),
                                 'done|WARN — agent claimed WARN')

    def test_newer_review_outside_the_notes_stops_the_merge(self):
        # Review finding: an old recorded OK, then a newer BLOCK written to
        # the log only (manual router, or fleetd with the flag off).
        with tempfile.TemporaryDirectory() as tmp:
            log = _log(tmp, 'T|PR-REVIEW|pr-review|done|OK — agent claimed PASS',
                       'T|PR-REVIEW|pr-review|done|BLOCK — later review')
            with Installed(Store()):
                cl.note(TID, cl.STEP_RESULT,
                        'PR-REVIEW|pr-review|done|OK — agent claimed PASS')
                self.assertEqual(orchestration._review_terminal(log, TID),
                                 'done|BLOCK — later review')
            log = _log(tmp, 'T|PR-REVIEW|pr-review|done|OK — x')
            with Installed(Store()):
                cl.note(TID, cl.STEP_RESULT, 'PR-REVIEW|pr-review|done|OK — x')
                self.assertEqual(orchestration._review_terminal(log, TID),
                                 'done|OK — x')
            log = _log(tmp)
            with Installed(Store()):
                cl.note(TID, cl.STEP_RESULT, 'PR-REVIEW|pr-review|done|OK — x')
                self.assertEqual(orchestration._review_terminal(log, TID), '')

    def test_no_tid_with_notes_on_is_not_ok(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = _log(tmp, 'T|PR-REVIEW|pr-review|done|OK — x')
            with Installed(Store()):
                self.assertEqual(orchestration._review_terminal(log), '')

    def test_not_ready_reads_the_log(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = _log(tmp, 'T|PR-REVIEW|pr-review|done|OK — x')
            with Installed(Store(ready=False)):
                self.assertEqual(orchestration._review_terminal(log, TID),
                                 'done|OK — x')

    def test_merge_lines_are_recorded(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = _log(tmp)
            with Installed(Store()) as store:
                self.assertTrue(orchestration._append(
                    log, '|META|pr-auto-merge|done|7',
                    note=cl.MERGE_ATTEMPT, tid=TID))
                self.assertEqual(
                    [e['line'] for e in store.entries[TID]],
                    ['META|pr-auto-merge|done|7'])
            self.assertIn('|META|pr-auto-merge|done|7',
                          Path(log).read_text())


class LoopCounters(unittest.TestCase):
    WARN = 'T|PR-REVIEW|pr-review|done|WARN — x'
    CYCLE = 'T|PR-REVIEW|pr-reconcile|done|cycle#1 reconciled'

    def test_floor_never_looser(self):
        log = [self.WARN]
        noted = [self.WARN, self.WARN, self.CYCLE]
        plain = phase_dispatch.resolve_loop_counters(log)
        floored = phase_dispatch.resolve_loop_counters(log, noted_lines=noted)
        self.assertEqual((plain['ITERATION'], plain['PR_FEEDBACK_CYCLE']),
                         (1, 0))
        self.assertEqual((floored['ITERATION'],
                          floored['PR_FEEDBACK_CYCLE']), (2, 1))
        # A forged extra log line still counts: stricter.
        more = phase_dispatch.resolve_loop_counters(
            [self.WARN] * 3, noted_lines=[self.WARN])
        self.assertEqual(more['ITERATION'], 3)
        # Unchanged without notes.
        self.assertEqual(phase_dispatch.resolve_loop_counters(log, None),
                         plain)


class HumanHoldUnchanged(unittest.TestCase):
    """D11: `human-hold-released` is not recorded and its reader is
    unchanged with the flag on (listed in report-7.md)."""

    def test_release_line_still_read_from_the_log(self):
        from fleetd import supervisor as sup
        with tempfile.TemporaryDirectory() as tmp:
            record = json.dumps({'parse_status': 'ok', 'reason': 'r'})
            (Path(tmp) / f'{TID}-pipeline.log').write_text(
                f'T|META|human-hold|info|{record}\n'
                'T|META|human-hold-released|info|h1\n')
            with mock.patch.object(sup, '_pipeline_log_path',
                                   lambda d, t: Path(tmp) /
                                   f'{t}-pipeline.log'), \
                    Installed(Store()):
                self.assertIsNone(sup._find_unreleased_human_hold(tmp, TID))


class GateStopReader(unittest.TestCase):

    def test_forged_marker_ends_no_hold(self):
        with tempfile.TemporaryDirectory() as tmp:
            marker = gate_hold.gate_stop_marker_msg('X', 'h1')
            log = _log(tmp, f'2026-12-11T11:00:00Z|META|gate-stop|fail|{marker}')
            cl.uninstall()
            self.assertTrue(gate_hold._gate_stop_recorded_for_hold(
                log, 'h1', '2026-12-11T09:00:00Z', TID))
            with Installed(Store()):
                self.assertFalse(gate_hold._gate_stop_recorded_for_hold(
                    log, 'h1', '2026-12-11T09:00:00Z', TID))
            with Installed(Store()):
                cl.note(TID, cl.GATE_STOP, f'META|gate-stop|fail|{marker}',
                        hold_id='h1')
                self.assertTrue(gate_hold._gate_stop_recorded_for_hold(
                    log, 'h1', '2026-12-11T09:00:00Z', TID))
                # A note older than the hold is another hold's.
                self.assertFalse(gate_hold._gate_stop_recorded_for_hold(
                    log, 'h1', '2026-12-11T11:00:00Z', TID))
                self.assertFalse(gate_hold._gate_stop_recorded_for_hold(
                    log, 'h2', '2026-12-11T09:00:00Z', TID))

    def test_hold_from_before_recording_reads_the_log(self):
        with tempfile.TemporaryDirectory() as tmp:
            marker = gate_hold.gate_stop_marker_msg('X', 'h1')
            log = _log(tmp, f'2026-12-11T07:30:00Z|META|gate-stop|fail|{marker}')
            # The hold is older than the first start that recorded lines.
            with Installed(Store(since='2026-12-11T08:00:00Z')):
                self.assertTrue(gate_hold._gate_stop_recorded_for_hold(
                    log, 'h1', '2026-12-11T07:00:00Z', TID))
                # No held_at: unknown age, the log as before.
                self.assertTrue(gate_hold._gate_stop_recorded_for_hold(
                    log, 'h1', '', TID))


class SameLogLinesFlagOn(unittest.TestCase):
    """Every log line is still written (Phase 10 removes lines, not this
    slice): each frozen scenario writes the same log lines with the flag
    on, and fleetd's review terminals are recorded as notes."""

    def test_every_scenario(self):
        from fleetd.tests import _cycle_trace as ct
        from fleetd.tests import _hermetic
        from fleetd.tests.test_facts_supervisor import FactsHarness
        fixture = json.loads(ct.FIXTURE.read_text())
        restore = _hermetic.isolate()
        try:
            for name, (complexity, script) in ct.scenarios().items():
                with self.subTest(scenario=name), \
                        FactsHarness(complexity) as h:
                    self.assertTrue(cl.installed())
                    if name == 'semi-auto-hold-release':
                        # The stub gate passes this semi-auto complex
                        # ticket at the release; the real gate passes it
                        # only on a person's approval in the manifest.
                        # Without one fleetd's rule holds it (slice 3, S2:
                        # the stricter wins), so the scenario gets the
                        # manifest the real gate would have read.
                        h.rec._manifest = lambda tid: {
                            'stage': 'Ready', 'approved': True,
                            'approval_provenance': 'human'}
                    logs = []
                    for label, op in script:
                        before = len(h.log.read_text().splitlines())
                        op(h)
                        h.drain()
                        step = h.snapshot(label, before)
                        logs.append(step['log'])
                    expected = [list(s['log']) for s in fixture[name]]
                    if name == 'adoption':
                        # Slice 3 (D7): an adopted position past the gate
                        # is lowered to STEP_3 with the flag on, so the
                        # entry gate runs again before the next spawn. Its
                        # two lines are the only difference.
                        gate = ['@TS@|GATE|gate|start|',
                                '@TS@|GATE|gate|done|auto-approved']
                        at = next(i for i, step in enumerate(logs)
                                  if step[:2] == gate)
                        self.assertEqual(logs[at][2:], expected[at])
                        expected[at] = gate + expected[at]
                    self.assertEqual(logs, expected)
                    # The review terminals; the `waiting` line fleetd
                    # writes at the STEP_4_6 spawn (#1012) is no note.
                    review = [ln for step in logs for ln in step
                              if '|PR-REVIEW|pr-review|done|' in ln
                              or '|PR-REVIEW|pr-review|fail|' in ln]
                    noted = cl.lines(ct.TID, cl.STEP_RESULT) or []
                    self.assertEqual(
                        len([e for e in noted
                             if e['line'].startswith('PR-REVIEW|pr-review|')]),
                        len(review))
                    for line in review:
                        self.assertIn(line.split('|', 1)[1],
                                      [e['line'] for e in noted])
                    h.sup.control_facts_stop()
                self.assertFalse(cl.installed())
        finally:
            restore()


if __name__ == '__main__':
    unittest.main()
