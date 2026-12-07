"""The maintenance sequence (STEP_5) under phase dispatch
(phase-dispatch-complete, design D9).

One worker per `sequence` entry, the sub-step kept in the stored position,
then the step's closing work: the GitNexus refresh with no lock held and
the `MAINTENANCE|maintenance|done|clean` line. `spawn_phase` is replaced, so
no worker is forked; the refresh script is a stub that records its call.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
              / 'dispatch-table.json')
DETECT_RESUME = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills'
                 / 'ticket-detect-resume' / 'detect-resume.sh')
TID = 'TST-1'
STEP = 'STEP_5'
DONE = '|MAINTENANCE|maintenance|done|clean'


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class PositionFormatTest(unittest.TestCase):

    def test_the_writer_and_the_parser_agree(self):
        for index in (0, 1, 2, 17):
            with self.subTest(index=index):
                position = phase_mod.sequence_position(STEP, index)
                self.assertEqual(position, f'{STEP}#{index}')
                self.assertEqual(phase_mod.parse_position(position),
                                 (STEP, index))

    def test_a_position_with_no_index_is_sub_step_0(self):
        cases = {'STEP_5': ('STEP_5', 0), 'STEP_4_5': ('STEP_4_5', 0),
                 'STEP_5#': ('STEP_5', 0), 'STEP_5#x': ('STEP_5', 0),
                 'STEP_5#-3': ('STEP_5', 0), '': ('', 0), None: ('', 0)}
        for position, expected in cases.items():
            with self.subTest(position=position):
                self.assertEqual(phase_mod.parse_position(position), expected)

    def test_only_phase_dispatch_writes_or_splits_the_format(self):
        # One writer, one parser: no other fleetd module builds or splits
        # a position by hand.
        fleetd = Path(sup_mod.__file__).resolve().parent
        for path in sorted(fleetd.glob('*.py')):
            if path.name == 'phase_dispatch.py':
                continue
            text = path.read_text()
            for needle in ("'#'", '"#"', "STEP_5#", "}#{"):
                self.assertNotIn(needle, text, f'{path.name}: {needle}')


class SpawnBuildTest(unittest.TestCase):

    def setUp(self):
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)

    def test_each_entry_builds_its_own_spawn(self):
        entries = phase_mod.sequence_entries(self.table, STEP)
        self.assertEqual([e['step'] for e in entries],
                         ['document', 'wiki-maintenance'])
        for index, entry in enumerate(entries):
            spawn = phase_mod.build_sequence_spawn(
                self.table, STEP, index, TID, '/x/log')
            self.assertEqual(spawn.step, entry['step'])
            self.assertEqual(spawn.phase, 'MAINTENANCE')
            self.assertTrue(spawn.prompt.startswith(f'{entry["skill"]} {TID}'))
            self.assertEqual(spawn.env['FLEET_DISPATCH_STEP_ID'], STEP)
            self.assertEqual(spawn.agent, entry['agent'])

    def test_no_sub_step_past_the_last(self):
        with self.assertRaises(phase_mod.PhaseSpawnError):
            phase_mod.build_sequence_spawn(self.table, STEP, 2, TID, '/x/log')
        self.assertEqual(phase_mod.sequence_entries(self.table, 'STEP_4'), [])


class _Case(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        self.state_dir = self.root / 'logs'
        self.state_dir.mkdir()
        (self.root / 'repos').mkdir()
        self.lib = self.root / 'lib'
        self.lib.mkdir()
        self.ran = self.root / 'refresh-ran.txt'
        self._refresh_stub()
        self.log = self.state_dir / f'{TID}-pipeline.log'
        self.log.write_text('2026-01-01T00:00:00Z|META|schema|info|1\n')
        env = mock.patch.dict(os.environ, {
            'CLAUDE_SKILLS_LIB': str(self.lib),
            'FLEET_DISPATCH_TABLE': str(TABLE_PATH),
            'REPOS_ROOT': str(self.root / 'repos'),
        })
        env.start()
        self.addCleanup(env.stop)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'))
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)
        self.spawned = []
        self.next_steps = []
        patch = mock.patch.object(self.sup, 'spawn_phase', self._spawn_phase)
        patch.start()
        self.addCleanup(patch.stop)

    def _refresh_stub(self, body='exit 0'):
        script = self.lib / 'gitnexus-refresh.sh'
        script.write_text(
            '#!/usr/bin/env bash\n'
            f'printf "%s\\n" "$*" >> "{self.ran}"\n{body}\n')
        script.chmod(0o755)

    def _spawn_phase(self, tid, step_id, log_file, table=None, **kwargs):
        self.spawned.append((step_id, kwargs.get('sequence_index')))
        return 1

    def position(self):
        stored = sup_mod._store_get_position(str(self.state_dir), TID)
        return stored['position']

    def lines(self):
        return self.log.read_text().splitlines()

    def has(self, fragment):
        return any(fragment in line for line in self.lines())

    def dispatch(self, index=0):
        return self.sup._dispatch_step_locked(
            TID, STEP, self.table, str(self.log), '', '', 'd',
            sequence_index=index)

    def reap(self, index, exit_code=0):
        entry = {'phase': 'MAINTENANCE', 'step_id': STEP,
                 'sequence_index': index, 'log_file': str(self.log),
                 'hb_log_file': '', 'env_file': '', 'reason': 'd',
                 'log_line_offset': len(self.lines()), 'generation': 1}
        self.sup._advance_phase_dispatch_locked(TID, entry, exit_code, 'exit')

    def drain(self):
        """The main loop's off-lock pass; the next step is recorded."""
        real = self.sup._dispatch_step_locked

        def record(tid, step_id, *args, **kwargs):
            self.next_steps.append(step_id)
            return True

        with mock.patch.object(self.sup, '_dispatch_step_locked', record):
            self.sup._drain_offlock()
        self.assertIs(self.sup._dispatch_step_locked.__func__,
                      real.__func__)

    def refresh_calls(self):
        return self.ran.read_text().splitlines() if self.ran.exists() else []


class SequenceTest(_Case):

    def test_both_sub_steps_then_the_refresh_and_the_closing_line(self):
        self.assertTrue(self.dispatch())
        self.assertEqual(self.position(), 'STEP_5#0')
        self.reap(0)
        self.assertEqual(self.spawned, [(STEP, 0), (STEP, 1)])
        self.assertEqual(self.position(), 'STEP_5#1')
        self.reap(1)
        # Nothing more is spawned; the closing work waits for the drain.
        self.assertEqual(len(self.spawned), 2)
        self.assertEqual(self.position(), 'STEP_5#2')
        self.assertIn(TID, self.sup._offlock_busy)
        self.assertFalse(self.has(DONE))
        self.assertEqual(self.refresh_calls(), [])
        self.drain()
        self.assertEqual(self.refresh_calls(), [f'{TID} {self.log}'])
        self.assertEqual(sum(DONE in line for line in self.lines()), 1)
        self.assertEqual(self.next_steps, ['STEP_6'])
        self.assertNotIn(TID, self.sup._offlock_busy)
        self.assertFalse(self.has('|META|sequence|'))

    def test_a_failed_first_sub_step_warns_and_the_second_still_runs(self):
        self.dispatch()
        self.reap(0, exit_code=1)
        self.assertEqual(self.spawned, [(STEP, 0), (STEP, 1)])
        self.assertTrue(self.has(
            '|META|sequence|warn|document failed (exit 1'))
        self.reap(1, exit_code=1)
        self.drain()
        self.assertTrue(self.has(
            '|META|sequence|warn|wiki-maintenance failed (exit 1'))
        self.assertTrue(self.has(DONE))
        self.assertEqual(self.next_steps, ['STEP_6'])

    def test_the_refresh_gets_named_values_only(self):
        self._refresh_stub(f'env > "{self.root}/refresh-env.txt"')
        with mock.patch.dict(os.environ, {'SEQ_NOT_PASSED': 'x',
                                          'LINEAR_API_KEY': 'k'}):
            self.dispatch(2)
            self.drain()
        seen = (self.root / 'refresh-env.txt').read_text()
        self.assertNotIn('SEQ_NOT_PASSED', seen)
        self.assertNotIn('LINEAR_API_KEY', seen)
        self.assertIn(f'REPOS_ROOT={self.root / "repos"}', seen)

    def test_a_refresh_that_fails_is_a_warning_and_the_step_closes(self):
        for body, detail in (('exit 3', 'exit 3'), (None, 'not found')):
            with self.subTest(detail=detail):
                self.log.write_text('2026-01-01T00:00:00Z|META|schema|info|1\n')
                self.next_steps = []
                if body is None:
                    (self.lib / 'gitnexus-refresh.sh').unlink()
                else:
                    self._refresh_stub(body)
                self.dispatch(2)
                self.drain()
                self.assertTrue(self.has(
                    '|META|sequence|warn|gitnexus refresh not run: '), detail)
                self.assertTrue(self.has(detail))
                self.assertTrue(self.has(DONE))
                self.assertEqual(self.next_steps, ['STEP_6'])


class ResumeTest(_Case):

    def _first_dispatch(self):
        """A fleetd start that finds the ticket in the queue."""
        fields = {'LOG_FILE': str(self.log), 'HB_LOG_FILE': '',
                  'ENV_FILE': '', 'REPOS_ROOT': str(self.root / 'repos')}
        result = mock.Mock(action=sup_mod._preamble_mod.ACTION_PROCEED,
                           fields=fields, detail='', gate_stop_code='')
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result):
            return self.sup._dispatch_phase_locked(TID, 'dispatched')

    def test_a_restart_between_the_sub_steps_resumes_at_sub_step_1(self):
        self.dispatch()
        self.reap(0)
        self.assertEqual(self.position(), 'STEP_5#1')
        self.spawned = []
        # The second worker died with the old fleetd; a new one starts.
        self.assertTrue(self._first_dispatch())
        self.assertEqual(self.spawned, [(STEP, 1)])
        self.assertEqual(self.position(), 'STEP_5#1')

    def test_a_restart_before_the_closing_work_does_only_that(self):
        sup_mod._store_record_position(
            str(self.state_dir), TID, phase_mod.sequence_position(STEP, 2))
        self.assertTrue(self._first_dispatch())
        self.assertEqual(self.spawned, [])
        self.drain()
        self.assertEqual(len(self.refresh_calls()), 1)
        self.assertTrue(self.has(DONE))
        self.assertEqual(self.next_steps, ['STEP_6'])

    def test_a_position_stored_in_the_old_format_resumes_at_sub_step_0(self):
        sup_mod._store_record_position(str(self.state_dir), TID, STEP)
        self.assertTrue(self._first_dispatch())
        self.assertEqual(self.spawned, [(STEP, 0)])
        self.assertEqual(self.position(), 'STEP_5#0')

    def test_a_close_that_was_already_written_is_not_written_twice(self):
        with open(self.log, 'a') as fh:
            fh.write('2026-01-01T00:00:05Z|MAINTENANCE|document|done|ok\n'
                     f'2026-01-01T00:00:09Z{DONE}\n')
        self.dispatch(2)
        self.drain()
        self.assertEqual(self.refresh_calls(), [])
        self.assertEqual(sum(DONE in line for line in self.lines()), 1)
        self.assertEqual(self.next_steps, ['STEP_6'])

    def test_detect_resume_routes_the_closed_log_to_step_6(self):
        with open(self.log, 'a') as fh:
            fh.write('2026-01-01T00:00:01Z|MAINTENANCE|document|done|ok\n')
        env = dict(os.environ)
        env.update({'CLAUDE_SKILLS_LIB': str(_hermetic.CHECKOUT_LIB),
                    'FLEET_PIPELINE_LOG_DIR': str(self.state_dir),
                    'REPOS_ROOT': str(self.root / 'repos')})

        def resume_step():
            proc = subprocess.run(
                ['bash', str(DETECT_RESUME), TID], capture_output=True,
                text=True, timeout=60, cwd=str(self.root), env=env)
            self.assertEqual(proc.returncode, 0, proc.stderr[-400:])
            return phase_mod.parse_detect_resume_block(
                proc.stdout)['RESUME_STEP']

        # Without the closing line a resumed run would do STEP_5 again.
        self.assertEqual(resume_step(), STEP)
        self.dispatch(2)
        self.drain()
        self.assertEqual(resume_step(), 'STEP_6')


class StaleCloseTest(_Case):

    def _closed_nothing(self, reason):
        self.assertEqual(self.refresh_calls(), [])
        self.assertFalse(self.has(DONE))
        self.assertEqual(self.next_steps, [])
        self.assertTrue(self.has(f'|META|sequence|warn|close skipped: '
                                 f'{reason}'))
        self.assertNotIn(TID, self.sup._offlock_busy)

    def test_a_stopped_ticket_is_not_closed(self):
        self.dispatch(2)
        with mock.patch.object(sup_mod, '_collect_stop_pinned_tids',
                               return_value={TID}):
            self.drain()
        self._closed_nothing('the ticket is stopped')

    def test_a_cancelled_ticket_is_not_closed(self):
        self.dispatch(2)
        with mock.patch.object(
                sup_mod._gate_hold_mod, '_read_ticket_manifest',
                return_value={'stage': 'Canceled'}):
            self.drain()
        self._closed_nothing('the ticket is cancelled')

    def test_a_superseded_generation_is_not_closed(self):
        self.dispatch()
        self.reap(0)
        self.reap(1)
        (self.state_dir / f'{TID}-fence').write_text(
            '{"fenced_generation": 1}')
        self.drain()
        self._closed_nothing('generation 1 is superseded')

    def test_a_close_parked_by_a_restart_is_fenced_too(self):
        # No reaped worker names a generation here; the close still has
        # one, so a kill between the park and the drain stops it.
        self.dispatch(2)
        generation = self.sup._offlock_jobs[0]['generation']
        self.assertGreater(generation, 0)
        (self.state_dir / f'{TID}-fence').write_text(
            '{"fenced_generation": %d}' % generation)
        self.drain()
        self._closed_nothing(f'generation {generation} is superseded')

    def test_a_stop_during_the_refresh_writes_no_closing_line(self):
        self.dispatch(2)
        pinned = iter([set(), {TID}])
        with mock.patch.object(sup_mod, '_collect_stop_pinned_tids',
                               side_effect=lambda *_a: next(pinned)):
            self.drain()
        self.assertEqual(len(self.refresh_calls()), 1)
        self.assertFalse(self.has(DONE))
        self.assertEqual(self.next_steps, [])

    def test_an_exception_is_in_the_ticket_log_by_type(self):
        self.dispatch(2)
        with mock.patch.object(self.sup, '_sequence_refresh',
                               side_effect=RuntimeError('/secret/path')):
            self.drain()
        self.assertTrue(self.has(
            '|META|sequence|fail|close failed: RuntimeError'))
        self.assertNotIn('/secret/path', self.log.read_text())
        self.assertNotIn(TID, self.sup._offlock_busy)


class HookTest(_Case):

    def test_the_hook_is_asked_before_every_sub_step_and_the_close(self):
        asked = []

        def hook(tid, step_from, step_to, position):
            asked.append((step_to, position))
            return phase_mod.TRANSITION_ALLOW

        with mock.patch.object(phase_mod, 'transition_hook', hook):
            self.dispatch()
            self.reap(0)
            self.reap(1)
        self.assertEqual(asked, [(STEP, ''), (STEP, 'STEP_5#0'),
                                 (STEP, 'STEP_5#1')])

    def test_a_refusal_spawns_no_sub_step(self):
        with mock.patch.object(phase_mod, 'transition_hook',
                               return_value='deny'):
            self.assertFalse(self.dispatch())
            self.reap(0)
        self.assertEqual(self.spawned, [])
        self.assertEqual(self.sup._offlock_jobs, [])


if __name__ == '__main__':
    unittest.main()
