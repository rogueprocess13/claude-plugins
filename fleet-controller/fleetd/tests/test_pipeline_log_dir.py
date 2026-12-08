"""
fleetd builds a ticket's pipeline log path from the resolved log directory.

The per-ticket log directory (`_resolved_log_dir`: an absolute
`FLEET_PIPELINE_LOG_DIR`, else the workspace anchor, else the state
directory) is not always the state directory. Every reader and writer of
`<tid>-pipeline.log` in `supervisor.py` must use it, through one helper:

  - log directory != state directory: the log-directory file is read and
    written, and a `<state dir>/<tid>-pipeline.log` left from before is not
    read, not appended to, not adopted and not deleted;
  - log directory == state directory: every path is the one built before.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_pipeline_log_dir.py -v
"""

import ast
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import supervisor as sup_mod  # noqa: E402

TID = 'TST-1'
STRAY_TID = 'TST-9'

RUN_ID_LINE = ('2026-01-01T00:00:00Z|META|run-id|info|'
               + json.dumps({'run_id': 'run-in-log-dir', 'gen': 3}))
STRAY_RUN_ID_LINE = ('2026-01-01T00:00:00Z|META|run-id|info|'
                     + json.dumps({'run_id': 'run-in-state-dir', 'gen': 3}))
HOLD_LINE = ('2026-01-01T00:00:01Z|META|human-hold|waiting|'
             + json.dumps({'parse_status': 'ok', 'where': 'log-dir'}))
STRAY_HOLD_LINE = ('2026-01-01T00:00:01Z|META|human-hold|waiting|'
                   + json.dumps({'parse_status': 'ok', 'where': 'state-dir'}))
OUTCOME_LINE = '2026-01-01T00:00:02Z|META|outcome|done|Smooth'


def _helper(test, name):
    fn = getattr(sup_mod, name, None)
    if fn is None:
        test.fail(f'supervisor.{name} missing')
    return fn


class _Dirs(unittest.TestCase):
    """A state dir and a log dir under one temp root, env pinned per class."""

    SPLIT = True

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = Path(self._tmp.name).resolve()
        self.state_dir = root / 'state'
        self.state_dir.mkdir()
        if self.SPLIT:
            self.log_dir = root / 'logs'
            self.log_dir.mkdir()
        else:
            self.log_dir = self.state_dir
        env = {k: v for k, v in os.environ.items()
               if k not in ('FLEET_PIPELINE_LOG_DIR', 'REPOS_ROOT')}
        if self.SPLIT:
            env['FLEET_PIPELINE_LOG_DIR'] = str(self.log_dir)
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _write(self, directory, tid, *lines):
        path = Path(directory) / f'{tid}-pipeline.log'
        path.write_text(''.join(line + '\n' for line in lines))
        return path

    def _supervisor(self):
        return sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'fleetd.pid'),
            port=0, fleet_lib_dir=str(self.state_dir / 'no-lib'),
            spawn_enabled=False)


class TestLogDirDiffersFromStateDir(_Dirs):
    """Every site reads and writes the log-directory file."""

    def test_helper_points_at_the_log_dir(self):
        path = _helper(self, '_pipeline_log_path')(self.state_dir, TID)
        self.assertEqual(Path(path), self.log_dir / f'{TID}-pipeline.log')

    def test_append_writes_the_log_dir_file(self):
        sup_mod._append_pipeline_log_line(
            self.state_dir, TID, 'META', 'note', 'info', 'hello')
        log = self.log_dir / f'{TID}-pipeline.log'
        self.assertTrue(log.is_file())
        self.assertTrue(log.read_text().endswith('|META|note|info|hello\n'))
        self.assertFalse((self.state_dir / f'{TID}-pipeline.log').exists())

    def test_last_run_id_reads_the_log_dir_file(self):
        self._write(self.log_dir, TID, RUN_ID_LINE)
        self.assertEqual(
            sup_mod._last_run_id_for_generation(self.state_dir, TID, 3),
            'run-in-log-dir')

    def test_open_run_id_reads_the_log_dir_file(self):
        self._write(self.log_dir, TID, RUN_ID_LINE)
        self.assertEqual(
            sup_mod._open_run_id(self.state_dir, TID, 3), 'run-in-log-dir')

    def test_terminal_check_reads_the_log_dir_file(self):
        self._write(self.log_dir, TID, RUN_ID_LINE, OUTCOME_LINE)
        self.assertTrue(sup_mod._log_reached_terminal(self.state_dir, TID))

    def test_human_hold_reads_the_log_dir_file(self):
        self._write(self.log_dir, TID, HOLD_LINE)
        record = sup_mod._find_unreleased_human_hold(self.state_dir, TID)
        self.assertEqual((record or {}).get('where'), 'log-dir')

    def test_foreign_run_reads_the_log_dir_file(self):
        self._write(self.log_dir, TID, RUN_ID_LINE)
        phase = mock.Mock()
        phase.detect_foreign_run.return_value = None
        with mock.patch.object(sup_mod, '_phase_mod', phase):
            sup_mod._foreign_run_for_tid(self.state_dir, TID)
        self.assertEqual(phase.detect_foreign_run.call_args[0][1],
                         [RUN_ID_LINE])

    def test_gate_held_notice_names_the_log_dir_file(self):
        lib = self.state_dir / 'lib'
        lib.mkdir()
        (lib / 'fleet-notify.sh').write_text('')
        with mock.patch.object(sup_mod.subprocess, 'run') as run:
            sup_mod._notify_gate_held(
                str(lib), self.state_dir, TID, 'hold-1', 'why')
        argv = run.call_args[0][0]
        self.assertIn(str(self.log_dir / f'{TID}-pipeline.log'), argv)
        self.assertNotIn(str(self.state_dir / f'{TID}-pipeline.log'), argv)

    def test_worker_status_knows_a_log_dir_ticket(self):
        self._write(
            self.log_dir, TID,
            '2026-01-01T00:00:00Z|META|tokens|info|'
            + json.dumps({'input': 5, 'output': 7}))
        sup = self._supervisor()
        with mock.patch.object(sup_mod, '_read_confidence_predicted',
                               return_value=None):
            status = sup.get_worker_status(TID)
        self.assertIsNotNone(status)
        self.assertEqual(status['tokens_used_so_far'],
                         sup_mod._sum_tokens(self.log_dir / f'{TID}-pipeline.log'))

    def test_hold_reconcile_hands_over_the_log_dir_file(self):
        sup = self._supervisor()
        gate = mock.Mock()
        gate.reconcile_hold.return_value = SimpleNamespace(
            action='hold', hold_id='h', gate_stop_code=None)
        phase = mock.Mock()
        with mock.patch.object(sup_mod, '_gate_hold_mod', gate), \
                mock.patch.object(sup_mod, '_phase_mod', phase), \
                mock.patch.object(sup_mod, '_store_held_tickets',
                                  return_value=[{'tid': TID}]):
            sup._hold_reconcile_pass()
        self.assertEqual(gate.reconcile_hold.call_args[0][3],
                         str(self.log_dir / f'{TID}-pipeline.log'))

    def _intake_tids(self, method):
        """The ticket ids an intake pass looks at."""
        seen = []

        def _held(_state_dir, tid):
            seen.append(tid)
            return True  # skip the rest of the pass for this ticket

        sup = self._supervisor()
        with mock.patch.object(sup_mod, '_gate_hold_mod', mock.Mock()), \
                mock.patch.object(sup_mod, '_store_ticket_is_held', _held):
            getattr(sup, method)()
        return seen

    def test_human_hold_intake_scans_the_log_dir(self):
        self._write(self.log_dir, TID, HOLD_LINE)
        self._write(self.state_dir, STRAY_TID, STRAY_HOLD_LINE)
        self.assertEqual(self._intake_tids('_human_hold_intake_pass'), [TID])

    def test_gate_hold_intake_scans_the_log_dir(self):
        self._write(self.log_dir, TID, HOLD_LINE)
        self._write(self.state_dir, STRAY_TID, STRAY_HOLD_LINE)
        self.assertEqual(self._intake_tids('_gate_hold_intake_pass'), [TID])


class TestStrayStateDirLogIsIgnored(_Dirs):
    """A `<state dir>/<tid>-pipeline.log` from before is left alone."""

    def setUp(self):
        super().setUp()
        self.stray = self._write(
            self.state_dir, TID, STRAY_RUN_ID_LINE, STRAY_HOLD_LINE,
            OUTCOME_LINE)
        self.stray_text = self.stray.read_text()

    def tearDown(self):
        # Never appended to, never deleted.
        self.assertEqual(self.stray.read_text(), self.stray_text)

    def test_not_appended_to(self):
        sup_mod._append_pipeline_log_line(
            self.state_dir, TID, 'META', 'note', 'info', 'hello')
        self.assertTrue((self.log_dir / f'{TID}-pipeline.log').is_file())

    def test_not_read_by_the_run_id_readers(self):
        self.assertIsNone(
            sup_mod._last_run_id_for_generation(self.state_dir, TID, 3))
        self.assertNotEqual(
            sup_mod._open_run_id(self.state_dir, TID, 3), 'run-in-state-dir')

    def test_not_read_by_the_terminal_check(self):
        self.assertFalse(sup_mod._log_reached_terminal(self.state_dir, TID))

    def test_not_read_by_the_human_hold_reader(self):
        self.assertIsNone(
            sup_mod._find_unreleased_human_hold(self.state_dir, TID))

    def test_not_read_by_the_foreign_run_check(self):
        phase = mock.Mock()
        phase.detect_foreign_run.return_value = None
        with mock.patch.object(sup_mod, '_phase_mod', phase):
            sup_mod._foreign_run_for_tid(self.state_dir, TID)
        self.assertEqual(phase.detect_foreign_run.call_args[0][1], [])

    def test_not_a_known_ticket(self):
        self.assertIsNone(self._supervisor().get_worker_status(TID))

    def test_counted_once_at_start_up(self):
        count = _helper(self, '_count_stray_pipeline_logs')
        self.assertEqual(count(self.state_dir), 1)
        sup = self._supervisor()
        out = io.StringIO()
        with redirect_stdout(out):
            sup.report_stray_pipeline_logs()
        lines = [ln for ln in out.getvalue().splitlines() if ln]
        self.assertEqual(len(lines), 1)
        self.assertIn('1 pipeline log', lines[0])
        self.assertIn(str(self.state_dir), lines[0])


class TestLogDirIsStateDir(_Dirs):
    """The normal deployment: nothing changes."""

    SPLIT = False

    def test_helper_builds_the_path_built_before(self):
        path = _helper(self, '_pipeline_log_path')(self.state_dir, TID)
        self.assertEqual(path, Path(self.state_dir) / f'{TID}-pipeline.log')

    def test_relative_state_dir_stays_relative(self):
        old = os.getcwd()
        os.chdir(self.state_dir.parent)
        self.addCleanup(os.chdir, old)
        path = _helper(self, '_pipeline_log_path')('state', TID)
        self.assertEqual(str(path), f'state/{TID}-pipeline.log')

    def test_env_naming_the_state_dir_changes_nothing(self):
        with mock.patch.dict(os.environ,
                             {'FLEET_PIPELINE_LOG_DIR': str(self.state_dir)}):
            path = _helper(self, '_pipeline_log_path')(self.state_dir, TID)
        self.assertEqual(path, Path(self.state_dir) / f'{TID}-pipeline.log')

    def test_symlinked_state_dir_keeps_the_path_as_given(self):
        link = self.state_dir.parent / 'state-link'
        link.symlink_to(self.state_dir, target_is_directory=True)
        fn = _helper(self, '_pipeline_log_path')
        self.assertEqual(str(fn(link, TID)), f'{link}/{TID}-pipeline.log')
        # The log dir named by its real path, the state dir by the link:
        # one directory, so still the path as given.
        with mock.patch.dict(os.environ,
                             {'FLEET_PIPELINE_LOG_DIR': str(self.state_dir)}):
            self.assertEqual(str(fn(link, TID)), f'{link}/{TID}-pipeline.log')
            self.assertEqual(
                _helper(self, '_count_stray_pipeline_logs')(link), 0)

    def test_trailing_slash_state_dir_builds_the_path_built_before(self):
        given = f'{self.state_dir}/'
        path = _helper(self, '_pipeline_log_path')(given, TID)
        self.assertEqual(path, Path(given) / f'{TID}-pipeline.log')
        self.assertEqual(str(path), f'{self.state_dir}/{TID}-pipeline.log')
        with mock.patch.dict(os.environ, {'FLEET_PIPELINE_LOG_DIR': given}):
            self.assertEqual(
                _helper(self, '_pipeline_log_path')(self.state_dir, TID),
                Path(self.state_dir) / f'{TID}-pipeline.log')

    def test_append_and_readers_use_the_state_dir_file(self):
        self._write(self.state_dir, TID, RUN_ID_LINE, HOLD_LINE)
        sup_mod._append_pipeline_log_line(
            self.state_dir, TID, 'META', 'note', 'info', 'hello')
        log = self.state_dir / f'{TID}-pipeline.log'
        self.assertTrue(log.read_text().endswith('|META|note|info|hello\n'))
        self.assertEqual(
            sup_mod._last_run_id_for_generation(self.state_dir, TID, 3),
            'run-in-log-dir')
        self.assertEqual(
            sup_mod._open_run_id(self.state_dir, TID, 3), 'run-in-log-dir')
        self.assertEqual(
            (sup_mod._find_unreleased_human_hold(self.state_dir, TID)
             or {}).get('where'), 'log-dir')
        self.assertFalse(sup_mod._log_reached_terminal(self.state_dir, TID))
        self.assertIsNotNone(self._supervisor().get_worker_status(TID))

    def test_no_stray_logs_and_no_start_up_line(self):
        self._write(self.state_dir, TID, RUN_ID_LINE)
        self.assertEqual(
            _helper(self, '_count_stray_pipeline_logs')(self.state_dir), 0)
        out = io.StringIO()
        with redirect_stdout(out):
            self._supervisor().report_stray_pipeline_logs()
        self.assertEqual(out.getvalue(), '')



class _StoreAndActivity:
    """Shared cases: the store sweep and the activity-log read follow the
    log dir; the database stays in the state dir."""

    def _ingested(self):
        """What a real store sweep saw: the set of ingested file paths."""
        seen = []
        asked = self.asked = []
        rebuilt = self.rebuilt = []

        class _Store:
            def import_legacy_state(self, state_dir):
                return 0

            def ingest_workspace(self, workspace):
                seen.append(workspace)
                return {}

            def ingest_sources(self):
                asked.append(True)
                return []

            def rebuild_projections(self, workspace):
                rebuilt.append(workspace)
                return {}

            def close(self):
                pass

        opened = []
        store_mod = mock.Mock()
        store_mod.open_store.side_effect = (
            lambda d: opened.append(d) or _Store())
        with mock.patch.object(sup_mod, '_store_mod', store_mod), \
                mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', True):
            sup_mod._store_bootstrap(str(self.state_dir))
            sup_mod._store_sync(str(self.state_dir))
        return opened, seen

    def _activity_path(self):
        phase = mock.Mock()
        phase.detect_foreign_run.return_value = None
        with mock.patch.object(sup_mod, '_phase_mod', phase):
            sup_mod._foreign_run_for_tid(self.state_dir, TID)
        return phase.detect_foreign_run.call_args[0][2]


class TestStoreAndActivityFollowTheLogDir(_StoreAndActivity, _Dirs):
    """Log dir != state dir (PR A0's follow-up)."""

    def test_the_store_sweeps_the_log_dir(self):
        opened, seen = self._ingested()
        self.assertEqual(opened, [str(self.state_dir)] * 2)
        self.assertEqual([Path(w) for w in seen], [self.log_dir] * 2)

    def test_a_real_store_projects_the_log_dir_log_only(self):
        if sup_mod._store_mod is None:
            self.skipTest('store module unavailable')
        self._write(self.log_dir, TID, RUN_ID_LINE)
        self._write(self.state_dir, STRAY_TID, STRAY_RUN_ID_LINE)
        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', True):
            sup_mod._store_sync(str(self.state_dir))
        st = sup_mod._store_mod.open_store(str(self.state_dir))
        try:
            rows = st.conn.execute(
                'SELECT source_path FROM ingest_state').fetchall()
        finally:
            st.close()
        self.assertEqual(
            [r[0] for r in rows],
            [str(self.log_dir / f'{TID}-pipeline.log')])
        self.assertTrue((self.state_dir / 'fleet-state.db').exists())

    def test_the_activity_log_is_read_from_the_log_dir(self):
        self.assertEqual(self._activity_path(),
                         str(self.log_dir / f'{TID}-activity.log'))

    def _msgs(self):
        st = sup_mod._store_mod.open_store(str(self.state_dir))
        try:
            return ([r[0] for r in st.conn.execute(
                        'SELECT msg FROM log_events WHERE tid = ? '
                        'ORDER BY line_no', (TID,))],
                    st.ingest_sources())
        finally:
            st.close()

    def test_rows_read_from_the_state_dir_are_rebuilt_at_bootstrap(self):
        # A store filled the old way: the sweep read a 2-line stray log in
        # the state dir. The real log has 3 other lines. Without the rebuild
        # lines 1 and 2 would stay the stray ones (first row per line wins).
        if sup_mod._store_mod is None:
            self.skipTest('store module unavailable')
        stray = ['2026-01-01T00:00:00Z|META|note|info|stray one',
                 '2026-01-01T00:00:01Z|META|note|info|stray two']
        real = ['2026-01-02T00:00:00Z|META|note|info|real one',
                '2026-01-02T00:00:01Z|META|note|info|real two',
                '2026-01-02T00:00:02Z|META|note|info|real three']
        self._write(self.state_dir, TID, *stray)
        self._write(self.log_dir, TID, *real)
        st = sup_mod._store_mod.open_store(str(self.state_dir))
        try:
            st.ingest_workspace(self.state_dir)
        finally:
            st.close()
        self.assertEqual(self._msgs()[0], ['stray one', 'stray two'])

        err = io.StringIO()
        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', True), \
                redirect_stderr(err):
            sup_mod._store_bootstrap(str(self.state_dir))
        msgs, sources = self._msgs()
        self.assertEqual(msgs, ['real one', 'real two', 'real three'])
        self.assertEqual(sources,
                         [str(self.log_dir / f'{TID}-pipeline.log')])
        self.assertEqual(err.getvalue().count('rebuilding the projections'),
                         1)

        # Once: the next start finds nothing outside the log dir.
        err = io.StringIO()
        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', True), \
                mock.patch.object(sup_mod._store_mod.FleetStore,
                                  'rebuild_projections') as rebuild, \
                redirect_stderr(err):
            sup_mod._store_bootstrap(str(self.state_dir))
        rebuild.assert_not_called()
        self.assertEqual(err.getvalue(), '')
        self.assertEqual(self._msgs()[0], ['real one', 'real two',
                                           'real three'])

    def test_the_rebuild_keeps_what_fleetd_wrote_itself(self):
        if sup_mod._store_mod is None:
            self.skipTest('store module unavailable')
        self._write(self.state_dir, TID, RUN_ID_LINE)
        self._write(self.log_dir, TID, RUN_ID_LINE)
        st = sup_mod._store_mod.open_store(str(self.state_dir))
        try:
            st.ingest_workspace(self.state_dir)
            st.record_worker_spawn(TID, 4242, generation=3, reason='test')
            before = [tuple(r) for r in st.conn.execute(
                'SELECT tid, generation, pid FROM workers')]
        finally:
            st.close()
        self.assertTrue(before)
        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', True), \
                redirect_stderr(io.StringIO()):
            sup_mod._store_bootstrap(str(self.state_dir))
        st = sup_mod._store_mod.open_store(str(self.state_dir))
        try:
            after = [tuple(r) for r in st.conn.execute(
                'SELECT tid, generation, pid FROM workers')]
        finally:
            st.close()
        self.assertEqual(after, before)

    def test_a_store_with_no_outside_source_is_not_rebuilt(self):
        self._ingested()
        self.assertEqual(self.asked, [True])
        self.assertEqual(self.rebuilt, [])


class TestStoreAndActivityWithOneDir(_StoreAndActivity, _Dirs):
    """Log dir == state dir: the paths built before."""

    SPLIT = False

    def test_the_store_sweeps_the_state_dir_as_given(self):
        opened, seen = self._ingested()
        self.assertEqual(opened, [str(self.state_dir)] * 2)
        self.assertEqual([str(w) for w in seen], [str(self.state_dir)] * 2)

    def test_a_real_store_records_the_same_source_path(self):
        if sup_mod._store_mod is None:
            self.skipTest('store module unavailable')
        self._write(self.state_dir, TID, RUN_ID_LINE)
        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', True):
            sup_mod._store_sync(str(self.state_dir))
        st = sup_mod._store_mod.open_store(str(self.state_dir))
        try:
            rows = st.conn.execute(
                'SELECT source_path FROM ingest_state').fetchall()
        finally:
            st.close()
        self.assertEqual(
            [r[0] for r in rows],
            [str(Path(str(self.state_dir)) / f'{TID}-pipeline.log')])

    def test_bootstrap_never_asks_and_never_rebuilds(self):
        # Strict no-op: with one directory the store is not even asked for
        # its sources, whatever paths it holds.
        self._ingested()
        self.assertEqual(self.asked, [])
        self.assertEqual(self.rebuilt, [])

    def test_a_real_bootstrap_keeps_the_same_rows(self):
        if sup_mod._store_mod is None:
            self.skipTest('store module unavailable')
        self._write(self.state_dir, TID, RUN_ID_LINE, HOLD_LINE)

        def _rows():
            st = sup_mod._store_mod.open_store(str(self.state_dir))
            try:
                return ([tuple(r) for r in st.conn.execute(
                            'SELECT id, tid, line_no, msg FROM log_events '
                            'ORDER BY id')], st.ingest_sources())
            finally:
                st.close()

        err = io.StringIO()
        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', True), \
                mock.patch.object(sup_mod._store_mod.FleetStore,
                                  'rebuild_projections') as rebuild, \
                redirect_stderr(err):
            sup_mod._store_bootstrap(str(self.state_dir))
            first = _rows()
            # A source recorded under another spelling of the same directory
            # (a relative start, a link) must not count as outside.
            sup_mod._store_bootstrap(str(self.state_dir) + '/')
            sup_mod._store_bootstrap(str(self.state_dir))
        rebuild.assert_not_called()
        self.assertEqual(err.getvalue(), '')
        self.assertEqual(len(first[0]), 2)
        self.assertEqual(_rows()[0], first[0])

    def test_the_activity_log_path_is_the_one_built_before(self):
        self.assertEqual(
            self._activity_path(),
            str(Path(self.state_dir) / f'{TID}-activity.log'))


class TestResolveFailureIsFailSoft(_Dirs):
    """A log dir that cannot be resolved never raises into fleetd's loops."""

    def test_unresolvable_dir_reads_as_the_state_dir(self):
        for exc in (RuntimeError('Symlink loop'), OSError(40, 'loop')):
            with self.subTest(exc=type(exc).__name__), \
                    mock.patch.object(sup_mod, '_resolved_log_dir',
                                      side_effect=exc):
                self.assertEqual(
                    _helper(self, '_pipeline_log_path')(self.state_dir, TID),
                    Path(self.state_dir) / f'{TID}-pipeline.log')
                self.assertEqual(
                    _helper(self, '_count_stray_pipeline_logs')(
                        self.state_dir), 0)
                # The reap path's writer and readers do not raise either.
                sup_mod._append_pipeline_log_line(
                    self.state_dir, TID, 'META', 'note', 'info', 'hello')
                self.assertFalse(
                    sup_mod._log_reached_terminal(self.state_dir, TID))
                self.assertEqual(
                    _helper(self, '_pipeline_log_tids')(self.state_dir),
                    [TID])

    def test_symlink_loop_at_the_log_dir_does_not_raise(self):
        loop = self.state_dir.parent / 'loop'
        loop.symlink_to(loop)
        with mock.patch.dict(os.environ,
                             {'FLEET_PIPELINE_LOG_DIR': str(loop)}):
            sup_mod._append_pipeline_log_line(
                self.state_dir, TID, 'META', 'note', 'info', 'hello')
            self.assertFalse(
                sup_mod._log_reached_terminal(self.state_dir, TID))
            _helper(self, '_pipeline_log_tids')(self.state_dir)
            self._supervisor().report_stray_pipeline_logs()


class TestOnePlaceBuildsThePath(unittest.TestCase):
    """No function but the helpers spells the pipeline log's file name."""

    ALLOWED = {'_pipeline_log_path', '_pipeline_log_tids',
               '_count_stray_pipeline_logs'}

    def test_only_the_helpers_name_the_file(self):
        source = Path(sup_mod.__file__).read_text()
        tree = ast.parse(source)
        offenders = []

        def _docstring_node(fn):
            body = fn.body
            if (body and isinstance(body[0], ast.Expr)
                    and isinstance(body[0].value, ast.Constant)
                    and isinstance(body[0].value.value, str)):
                return body[0].value
            return None

        def _visit(node, owner):
            for child in ast.iter_child_nodes(node):
                if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                    doc = _docstring_node(child)
                    for sub in ast.iter_child_nodes(child):
                        if isinstance(sub, ast.Expr) and sub.value is doc:
                            continue
                        _scan(sub, child.name)
                else:
                    _scan(child, owner, descend=False)
                    _visit(child, owner)

        def _scan(node, owner, descend=True):
            nodes = ast.walk(node) if descend else [node]
            for sub in nodes:
                if (isinstance(sub, ast.Constant)
                        and isinstance(sub.value, str)
                        and '-pipeline.log' in sub.value
                        and '\n' not in sub.value
                        and owner not in self.ALLOWED):
                    offenders.append((owner, sub.lineno))

        _visit(tree, '<module>')
        self.assertEqual(
            offenders, [],
            'a function in supervisor.py names the pipeline log file itself: '
            'build the path with `_pipeline_log_path` (or list tickets with '
            '`_pipeline_log_tids`)')


if __name__ == '__main__':
    unittest.main()
