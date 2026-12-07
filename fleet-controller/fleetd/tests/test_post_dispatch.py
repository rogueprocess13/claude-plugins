"""Post-dispatch items after a reaped phase, crash-safe
(phase-dispatch-complete, slice 3; design D3 and D12).

Two layers:

- `fleetd/post_dispatch.py` on its own: the pending record, the order, a
  failed item that blocks and one that does not, a stop after each item, a
  table that changed under an open record, the timeouts.
- the supervisor's three call sites: the reap path, the inspector's reap and
  a fleetd that starts again with a record open.

No worker is forked. Kept out of `test_supervisor.py`, which is not to grow.
"""

import copy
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
from fleetd import post_dispatch  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests.test_phase_dispatch_coverage import _Base  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
              / 'dispatch-table.json')
TID = 'TST-1'

OK = orchestration.OK
FAILED = orchestration.FAILED


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Stop(BaseException):
    """fleetd is killed here."""


def _table(items):
    """The shipped table with STEP_4's post-dispatch list replaced."""
    data = json.loads(TABLE_PATH.read_text())
    for step in data['steps']:
        if step.get('step_id') == 'STEP_4':
            step['post_dispatch'] = copy.deepcopy(items)
    return phase_mod.DispatchTable(data, source='test')


def _bash(name, **extra):
    item = {'kind': 'bash', 'script': name, 'fleetd': 'run',
            'blocking': False}
    item.update(extra)
    return item


FOUR = [
    _bash('a.sh'),
    _bash('b.sh'),
    {'kind': 'inspector', 'phase': 'IMPLEMENT', 'fleetd': 'post-spawn'},
    {'kind': 'flow_trigger', 'trigger': 'implement-complete',
     'on_failure': 'log_and_continue', 'fleetd': 'run'},
    _bash('d.sh'),
]
NAMES = ['a.sh', 'b.sh', 'implement-complete', 'd.sh']


class _Module(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state = Path(self._tmp.name)
        self.log = self.state / f'{TID}-pipeline.log'
        self.log.write_text('')
        self.addCleanup(self._tmp.cleanup)
        self.calls = []
        self.failing = {}
        self.stop_before = None
        self.stop_after = None

    def _runner(self, item, ctx, lib_dir=None):
        name = item.get('script') or item.get('trigger')
        if self.stop_before == name:
            raise _Stop(name)
        self.calls.append(name)
        if self.stop_after == name:
            raise _Stop(name)
        status = self.failing.get(name, OK)
        return orchestration.StepResult(
            item['kind'], status, f'{name} detail',
            orchestration._is_blocking(item), 0 if status == OK else 1)

    def _runners(self):
        return {'bash': self._runner, 'flow_trigger': self._runner}

    def _open(self, table, next_step='STEP_4_5'):
        return post_dispatch.open_record(
            str(self.state), TID, 'STEP_4', 7, next_step, table,
            log_file=str(self.log))

    def _run(self, record, table, stage=post_dispatch.STAGE_ALL):
        return post_dispatch.run_pending(
            str(self.state), record, table,
            {'tid': TID, 'LOG_FILE': str(self.log)}, stage=stage,
            runners=self._runners())


class RecordTest(_Module):

    def test_the_record_lists_the_run_items_in_table_order(self):
        table = _table(FOUR + [
            {'kind': 'auto_merge', 'fleetd': 'run'},
            _bash('later.sh', fleetd='post-spawn')])
        record = self._open(table)
        self.assertEqual([i['name'] for i in record['items']],
                         NAMES + ['auto-merge'])
        self.assertEqual([i['after_inspector'] for i in record['items']],
                         [False, False, True, True, True])
        # What talks to the network never runs under the lock.
        self.assertEqual([i['off_lock'] for i in record['items']],
                         [False, False, True, False, True])
        self.assertEqual(
            (record['tid'], record['step'], record['generation'],
             record['next_step']), (TID, 'STEP_4', 7, 'STEP_4_5'))
        on_disk = json.loads(
            post_dispatch.record_path(self.state, TID).read_text())
        self.assertEqual(on_disk, record)

    def test_a_step_with_no_run_item_opens_no_record(self):
        table = _table([_bash('x.sh', fleetd='post-spawn')])
        self.assertIsNone(self._open(table))
        self.assertFalse(post_dispatch.has_items(table, 'STEP_4'))
        self.assertIsNone(post_dispatch.open_for(self.state, TID))

    def test_a_step_outside_the_list_opens_no_record(self):
        table = _table(FOUR)
        self.assertFalse(post_dispatch.has_items(table, 'STEP_2'))
        self.assertIsNone(post_dispatch.open_record(
            str(self.state), TID, 'STEP_2', 1, 'STEP_2_5', table))

    def test_a_file_that_is_not_this_ticket_s_record_is_ignored(self):
        path = post_dispatch.record_path(self.state, TID)
        for text in ('not json', '[]', json.dumps({'tid': 'TST-2',
                                                   'items': []}),
                     json.dumps({'tid': TID, 'items': 'x'}),
                     json.dumps({'tid': TID, 'items': ['x']})):
            with self.subTest(text=text):
                path.write_text(text)
                self.assertIsNone(post_dispatch.open_for(self.state, TID))
        path.unlink()
        target = self.state / 'elsewhere.json'
        target.write_text(json.dumps({'tid': TID, 'items': []}))
        path.symlink_to(target)
        self.assertIsNone(post_dispatch.open_for(self.state, TID))


class RunTest(_Module):

    def test_items_run_once_in_order_and_the_record_closes(self):
        table = _table(FOUR)
        results = self._run(self._open(table), table)
        self.assertEqual(self.calls, NAMES)
        self.assertEqual([r.status for r in results], [OK] * 4)
        self.assertIsNone(post_dispatch.open_for(self.state, TID))
        self.assertRegex(self.log.read_text(),
                         r'\|META\|post-dispatch\|info\|done STEP_4 gen=7\n')

    def test_the_first_stage_stops_at_the_inspector(self):
        table = _table(FOUR)
        record = self._open(table)
        self._run(record, table, stage=post_dispatch.STAGE_BEFORE_INSPECTOR)
        self.assertEqual(self.calls, ['a.sh', 'b.sh'])
        left = post_dispatch.open_for(self.state, TID)
        self.assertEqual([i['name'] for i in post_dispatch.pending(left)],
                         ['implement-complete', 'd.sh'])
        self._run(left, table)
        self.assertEqual(self.calls, NAMES)
        self.assertIsNone(post_dispatch.open_for(self.state, TID))

    def test_a_failure_that_does_not_block_is_logged_and_the_rest_runs(self):
        table = _table(FOUR)
        self.failing['b.sh'] = FAILED
        results = self._run(self._open(table), table)
        self.assertEqual(self.calls, NAMES)
        self.assertIsNone(post_dispatch.blocking_failure(results))
        self.assertRegex(
            self.log.read_text(),
            r'\|META\|post-dispatch\|warn\|STEP_4 b\.sh failed '
            r'\(continuing\): b\.sh detail\n')

    def test_a_failure_that_blocks_stops_the_later_items(self):
        items = copy.deepcopy(FOUR)
        del items[1]['blocking']        # a bash item blocks unless it says no
        table = _table(items)
        self.failing['b.sh'] = FAILED
        results = self._run(self._open(table), table)
        self.assertEqual(self.calls, ['a.sh', 'b.sh'])
        self.assertEqual(post_dispatch.blocking_failure(results).detail,
                         'b.sh detail')
        self.assertIn('STEP_4 b.sh failed (blocking)', self.log.read_text())
        # The record stays open and the gate is not marked: when the ticket
        # is dispatched again the gate runs again, then the rest.
        record = post_dispatch.open_for(self.state, TID)
        self.assertEqual([e['name'] for e in post_dispatch.pending(record)],
                         ['b.sh', 'implement-complete', 'd.sh'])
        self.failing = {}
        self.calls = []
        self._run(record, table)
        self.assertEqual(self.calls, ['b.sh', 'implement-complete', 'd.sh'])
        self.assertIsNone(post_dispatch.open_for(self.state, TID))

    def test_a_missing_script_entry_stops_the_sequence(self):
        table = _table(FOUR)
        self.failing['b.sh'] = orchestration.UNAVAILABLE
        results = self._run(self._open(table), table)
        self.assertEqual(self.calls, ['a.sh', 'b.sh'])
        self.assertIsNotNone(orchestration.unavailable_result(results))
        self.assertIn('|META|router-step|fail|ROUTER_STEP_UNAVAILABLE',
                      self.log.read_text())
        # Nothing is lost: the record stays open with the missing entry and
        # everything after it, `implement-complete` among them.
        record = post_dispatch.open_for(self.state, TID)
        self.assertEqual([e['name'] for e in post_dispatch.pending(record)],
                         ['b.sh', 'implement-complete', 'd.sh'])
        self.failing = {}
        self.calls = []
        self._run(record, table)
        self.assertEqual(self.calls, ['b.sh', 'implement-complete', 'd.sh'])
        self.assertIsNone(post_dispatch.open_for(self.state, TID))

    def test_a_not_yet_answer_is_logged_once_as_info(self):
        items = copy.deepcopy(FOUR)
        items[1]['fail_log'] = 'info-once'
        table = _table(items)
        self.failing['b.sh'] = FAILED
        for _attempt in range(3):
            self._run(self._open(table), table)
        text = self.log.read_text()
        self.assertEqual(text.count(
            '|META|post-dispatch|info|STEP_4 b.sh: not ok yet (continuing)'),
            1, text)
        self.assertNotIn('b.sh failed', text)

    def test_the_shipped_verify_refresh_is_the_info_once_item(self):
        table = phase_mod.DispatchTable.load(TABLE_PATH)
        marked = [i.get('script') + ' ' + ' '.join(i.get('args') or [])
                  for step in ('STEP_4', 'STEP_4_5')
                  for i in orchestration.orchestration_items(
                      table, step, 'post_dispatch')
                  if i.get('fail_log') == 'info-once']
        self.assertEqual(marked, ['return-completeness-check.sh --refresh'])


class StaleRecordTest(_Module):
    """A record that must not be resumed is closed, and says what it
    did not run."""

    def _record(self):
        return self._open(_table(FOUR))

    def test_a_fresh_record_is_not_stale(self):
        record = self._record()
        self.assertEqual(post_dispatch.stale_reason(record), '')
        self.assertEqual(post_dispatch.stale_reason(
            record, fenced_generation=6, position='STEP_4_5'), '')
        # A stop between opening the record and moving the position.
        self.assertEqual(post_dispatch.stale_reason(
            record, position='STEP_4'), '')

    def test_a_generation_the_fence_supersedes_is_stale(self):
        record = self._record()                 # generation 7
        for fenced in (7, 8):
            self.assertIn('superseded', post_dispatch.stale_reason(
                record, fenced_generation=fenced))

    def test_a_ticket_that_moved_on_is_stale(self):
        self.assertIn('STEP_6', post_dispatch.stale_reason(
            self._record(), position='STEP_6'))

    def test_an_old_or_undated_record_is_stale(self):
        import time
        record = self._record()
        late = time.time() + post_dispatch.MAX_AGE_S + 3600
        self.assertIn('ago', post_dispatch.stale_reason(record, now=late))
        record['opened_at'] = 'yesterday'
        self.assertIn('cannot be read', post_dispatch.stale_reason(record))

    def test_dropping_it_names_the_items_that_did_not_run(self):
        record = self._record()
        post_dispatch.mark(str(self.state), TID, record,
                           record['items'][0]['key'], OK)
        names = post_dispatch.drop_stale(str(self.state), record,
                                         str(self.log), 'generation 7 is '
                                         'superseded (fence at 8)')
        self.assertEqual(names, ['b.sh', 'implement-complete', 'd.sh'])
        self.assertIsNone(post_dispatch.open_for(self.state, TID))
        self.assertRegex(
            self.log.read_text(),
            r'\|META\|post-dispatch\|warn\|stale record of STEP_4 gen=7 '
            r'closed: generation 7 is superseded \(fence at 8\); not run: '
            r'b\.sh, implement-complete, d\.sh\n')
        self.assertEqual(self.calls, [])

    def test_a_pipe_in_a_detail_does_not_split_the_log_line(self):
        table = _table(FOUR)
        self.failing['a.sh'] = FAILED
        runner = self._runner

        def piped(item, ctx, lib_dir=None):
            result = runner(item, ctx, lib_dir=lib_dir)
            return result._replace(detail='x|META|outcome|info|y')
        post_dispatch.run_pending(
            str(self.state), self._open(table), table,
            {'tid': TID, 'LOG_FILE': str(self.log)},
            runners={'bash': piped, 'flow_trigger': piped})
        for line in self.log.read_text().splitlines():
            self.assertLessEqual(line.count('|'), 4, line)


class RestartTest(_Module):
    """Task 3.4: fleetd is killed after each item in turn, then starts."""

    def _restart(self, table):
        self.stop_before = self.stop_after = None
        record = post_dispatch.open_for(self.state, TID)
        self.assertIsNotNone(record, 'the record must outlive the stop')
        self.assertEqual(record['next_step'], 'STEP_4_5')
        self._run(record, table)

    def test_a_stop_between_two_items_runs_each_item_once(self):
        table = _table(FOUR)
        for name in NAMES:
            with self.subTest(stopped_before=name):
                self.calls = []
                self.stop_before = name
                with self.assertRaises(_Stop):
                    self._run(self._open(table), table)
                self._restart(table)
                self.assertEqual(self.calls, NAMES)
                self.assertIsNone(post_dispatch.open_for(self.state, TID))

    def test_a_stop_before_the_first_item_runs_all_of_them_once(self):
        table = _table(FOUR)
        self._open(table)
        self._restart(table)
        self.assertEqual(self.calls, NAMES)

    def test_a_stop_between_an_item_and_its_mark_repeats_that_item_only(self):
        # The stated window (design D3): one file write wide. The item whose
        # mark was not written runs once more; no other item runs twice.
        table = _table(FOUR)
        for name in NAMES:
            with self.subTest(stopped_after=name):
                self.calls = []
                self.stop_after = name
                with self.assertRaises(_Stop):
                    self._run(self._open(table), table)
                self._restart(table)
                for other in NAMES:
                    self.assertEqual(self.calls.count(other),
                                     2 if other == name else 1, self.calls)
        # `implement-complete` is the one with an event: at most two.
        self.assertLessEqual(self.calls.count('implement-complete'), 2)

    def test_an_item_the_table_no_longer_has_is_skipped_not_guessed(self):
        table = _table(FOUR)
        self.stop_before = 'b.sh'
        with self.assertRaises(_Stop):
            self._run(self._open(table), table)
        changed = _table([FOUR[0]] + FOUR[2:])      # b.sh is gone
        self.stop_before = None
        self._run(post_dispatch.open_for(self.state, TID), changed)
        self.assertEqual(self.calls, ['a.sh'])
        self.assertIn('not in the dispatch table any more',
                      self.log.read_text())
        self.assertIsNone(post_dispatch.open_for(self.state, TID))


class TimeoutTest(unittest.TestCase):
    """Design D12: local items run under the lock with a short bound."""

    def _seen(self, env=None):
        seen = {}

        def bash(item, ctx, lib_dir=None, timeout=None):
            seen['bash'] = timeout

        def flow(item, ctx, lib_dir=None, timeout=None):
            seen['flow'] = timeout
        with mock.patch.dict(os.environ, env or {}), \
                mock.patch.object(orchestration, 'run_bash_item', bash), \
                mock.patch.object(orchestration, 'run_flow_trigger', flow):
            os.environ.pop(router_step.TIMEOUT_ENV, None)
            os.environ.update(env or {})
            runners = post_dispatch._bounded_runners()
            runners['bash']({}, {})
            runners['flow_trigger']({}, {})
        return seen

    def test_thirty_seconds_and_sixty_for_a_trigger(self):
        self.assertEqual(self._seen(), {'bash': 30, 'flow': 60})

    def test_the_router_step_setting_overrides_both(self):
        self.assertEqual(self._seen({router_step.TIMEOUT_ENV: '7'}),
                         {'bash': 7, 'flow': 7})

    def test_every_kind_has_a_runner_and_only_bash_is_local(self):
        self.assertEqual(set(post_dispatch._bounded_runners()),
                         set(post_dispatch.RUN_KINDS))
        self.assertEqual(set(post_dispatch.LOCAL_KINDS), {'bash'})
        for kind in ('flow_trigger', 'auto_merge',
                     post_dispatch.FEEDBACK_KIND):
            self.assertIn(kind, post_dispatch.OFF_LOCK_KINDS)


# ── The supervisor's call sites ─────────────────────────────────────────────

class ReapTest(_Base):

    def _position(self):
        row = sup_mod._store_get_position(str(self.state_dir), TID)
        return (row or {}).get('position', '')

    def test_the_items_run_in_table_order_before_verify_is_spawned(self):
        sup = self._sup()
        spawn_phase, _iter, _fin = self._reap(sup, 'STEP_4', 'IMPLEMENT')
        names = [line.split()[0] for line in self._ran()]
        expected = [
            'flow-run.sh' if i['kind'] == 'flow_trigger' else i['name']
            for i in post_dispatch.plan_items(self._table(), 'STEP_4')]
        self.assertEqual(names, expected)
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_5')
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_the_trigger_carries_the_log_and_the_reaped_generation(self):
        self._reap(self._sup(), 'STEP_4', 'IMPLEMENT')
        flow = [line for line in self._ran()
                if line.startswith('flow-run.sh ')]
        self.assertEqual(flow, [
            f'flow-run.sh --log-file {self.log_file} {TID} '
            f'implement-complete --generation 1 '
            f'--state-dir {self.state_dir}'])

    def test_the_record_and_the_next_position_exist_before_the_first_item(
            self):
        sup = self._sup()
        seen = {}
        real = post_dispatch.run_pending

        def spy(state_dir, record, table, ctx, **kw):
            seen.setdefault('record', post_dispatch.open_for(state_dir, TID))
            seen.setdefault('position', self._position())
            seen.setdefault('ran', list(self._ran()))
            seen.setdefault('env', ctx.get('env'))
            return real(state_dir, record, table, ctx, **kw)
        with mock.patch.object(post_dispatch, 'run_pending',
                               side_effect=spy):
            self._reap(sup, 'STEP_4', 'IMPLEMENT')
        self.assertEqual(seen['ran'], [])
        self.assertEqual(seen['record']['next_step'], 'STEP_4_5')
        self.assertEqual(seen['record']['generation'], 1)
        self.assertEqual(seen['position'], 'STEP_4_5')
        # A named environment, not fleetd's whole one.
        self.assertIsInstance(seen['env'], dict)
        self.assertNotIn('FLEET_STARTUP_ENV_CHECK_PROBE', seen['env'])
        self.assertEqual(seen['env']['FLEET_GENERATION'], '1')
        # As `spawn_worker` sets them, whatever fleetd's own environment
        # holds: the fence check must read this state dir.
        self.assertEqual(seen['env']['FLEET_STATE_DIR'], str(self.state_dir))
        self.assertEqual(seen['env']['FLEET_PIPELINE_LOG_DIR'],
                         sup_mod._resolved_log_dir(self.state_dir))

    def test_a_failed_phase_runs_no_item(self):
        self._reap(self._sup(), 'STEP_4', 'IMPLEMENT', verdict='FAIL',
                   exit_code=1)
        self.assertEqual(self._ran(), [])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_a_step_outside_the_list_runs_no_item(self):
        self._reap(self._sup(), 'STEP_1', 'APPRAISE')
        self.assertEqual(self._ran(), [])
        self.assertNotIn('STEP_1', post_dispatch.STEPS)
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_a_review_that_did_not_pass_opens_no_record(self):
        # The merge and the feedback check follow a passed review only.
        _phase, spawn_iter, _fin = self._reap(
            self._sup(), 'STEP_4_6', 'PR-REVIEW', verdict='WARN')
        self.assertEqual(self._ran(), [])
        spawn_iter.assert_called_once()
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_a_blocking_failure_makes_the_step_a_fail_for_the_decision(self):
        sup = self._sup()
        blocked = orchestration.StepResult('bash', FAILED, 'no', True, 1)
        decisions = []
        real_next = phase_mod.next_step

        def spy(table, step_id, result, counters, **kw):
            decisions.append(result.result)
            return real_next(table, step_id, result, counters, **kw)
        with mock.patch.object(post_dispatch, 'run_pending',
                               return_value=[blocked]), \
                mock.patch.object(phase_mod, 'next_step', side_effect=spy):
            self._reap(sup, 'STEP_4', 'IMPLEMENT')
        self.assertEqual(decisions, ['done', 'fail'])

    def test_a_missing_script_entry_ends_the_step_in_the_gate_stop(self):
        sup = self._sup()
        (self.stub_lib / 'outcome-label-check.sh').write_text(
            '#!/usr/bin/env bash\necho "usage: old <tid>" >&2\nexit 2\n')
        spawn_phase, _iter, finalize = self._reap(sup, 'STEP_4', 'IMPLEMENT')
        spawn_phase.assert_not_called()
        self.assertEqual(
            finalize.call_args[0][3],
            orchestration.GATE_STOP_ROUTER_STEP_UNAVAILABLE)
        self.assertEqual([line for line in self._ran()
                          if 'implement-complete' in line], [])
        # The record outlives the stop, with every item still to run.
        record = post_dispatch.open_for(self.state_dir, TID)
        self.assertEqual(
            [e['name'] for e in post_dispatch.pending(record)],
            [i['name'] for i in post_dispatch.plan_items(self._table(),
                                                         'STEP_4')])

    def test_a_blocking_failure_that_ends_the_step_keeps_the_record(self):
        sup = self._sup()
        blocked = orchestration.StepResult('bash', FAILED, 'no', True, 1)
        with mock.patch.object(post_dispatch, 'run_pending',
                               return_value=[blocked]):
            spawn_phase, _iter, _fin = self._reap(sup, 'STEP_4', 'IMPLEMENT')
        if spawn_phase.called:
            # The failed step is spawned again: that attempt opens its own.
            self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        else:
            self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))

    def test_an_error_inside_the_items_never_stops_the_transition(self):
        sup = self._sup()
        with mock.patch.object(post_dispatch, 'run_pending',
                               side_effect=RuntimeError('boom')):
            spawn_phase, _iter, _fin = self._reap(sup, 'STEP_4', 'IMPLEMENT')
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_5')
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))


class InspectorOrderTest(_Base):
    """Items listed after the inspector run after it (design D5)."""

    def _table_with_trigger_last(self):
        data = json.loads(TABLE_PATH.read_text())
        for step in data['steps']:
            if step.get('step_id') == 'STEP_4':
                items = step['post_dispatch']
                trigger = [i for i in items if i['kind'] == 'flow_trigger']
                rest = [i for i in items if i['kind'] != 'flow_trigger']
                step['post_dispatch'] = rest + trigger
        path = Path(self._tmp.name) / 'table.json'
        path.write_text(json.dumps(data))
        return path

    def test_the_trigger_waits_for_the_inspector_worker(self):
        path = self._table_with_trigger_last()
        sup = self._sup()
        ready = router_step.Inspector(True, 'ready', '', '')
        instructions = Path(self._tmp.name) / 'inspect.txt'
        instructions.write_text('inspect')
        ready = ready._replace(instructions_file=str(instructions))
        aux_seen = {}

        def _spawn_aux(tid, spawn, log_file, **kw):
            aux_seen['aux'] = kw.get('aux')
            aux_seen['ran'] = list(self._ran())

        def _post_spawn(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write('2026-11-11T10:00:00Z|META|phase-result|info|'
                         + json.dumps({'schema_version': 1,
                                       'phase': phase_arg, 'verifier': 'x',
                                       'claimed_verdict': 'PASS',
                                       'parse_status': 'ok',
                                       'parse_error': ''}) + '\n')
            return router_step.PostSpawn(True, '', '')

        with mock.patch.dict(os.environ, {'FLEET_DISPATCH_TABLE': str(path)}), \
                mock.patch.object(router_step, 'post_spawn',
                                  side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=ready), \
                mock.patch.object(router_step, 'build_inspector_spawn'), \
                mock.patch.object(router_step, 'inspector_done'), \
                mock.patch.object(sup, 'spawn_router_aux',
                                  side_effect=_spawn_aux), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(
                TID, self._entry('STEP_4', 'IMPLEMENT'), 0, 'exit')
            # The inspector worker is running: the trigger has not fired.
            self.assertFalse(any('implement-complete' in line
                                 for line in aux_seen['ran']))
            self.assertTrue(any(line.startswith('outcome-label-check.sh ')
                                for line in aux_seen['ran']))
            spawn_phase.assert_not_called()
            self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))
            # Its reap fires the trigger, then spawns verify.
            sup._advance_phase_dispatch_locked(
                TID, self._entry('INSPECTOR', 'IMPLEMENT',
                                 aux=aux_seen['aux']), 0, 'exit')
            # The trigger talks to the tracker: parked, not run under the
            # lock.
            self.assertFalse(any('implement-complete' in line
                                 for line in self._ran()))
            spawn_phase.assert_not_called()
            sup._drain_offlock()
        self.assertTrue(self._ran()[-1].startswith('flow-run.sh '))
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_5')
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))


class FleetdStartsAgainTest(_Base):
    """Spec: after a restart fleetd runs only the items not marked done and
    does not spawn the finished phase again."""

    def _preamble(self):
        result = mock.Mock()
        result.action = 'continue'
        result.fields = {'LOG_FILE': str(self.log_file), 'HB_LOG_FILE': '',
                         'ENV_FILE': ''}
        return result

    def _dispatch(self, sup):
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=self._preamble()), \
                mock.patch.object(sup, '_router_step_prescan_locked',
                                  return_value=False), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase, \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal') as finalize:
            sup._dispatch_phase_locked(TID, 'orphan-reconcile')
            sup._drain_offlock()
        return spawn_phase, finalize

    def _open_after(self, done):
        """A record as a stopped fleetd left it, with `done` items marked."""
        record = post_dispatch.open_record(
            str(self.state_dir), TID, 'STEP_4', 1, 'STEP_4_5', self._table(),
            log_file=str(self.log_file))
        for entry in record['items'][:done]:
            post_dispatch.mark(str(self.state_dir), TID, record,
                               entry['key'], OK)
        return record

    def test_the_remaining_items_run_and_implement_is_not_spawned(self):
        total = len(post_dispatch.plan_items(self._table(), 'STEP_4'))
        for done in range(total + 1):
            for position in ('STEP_4', 'STEP_4_5'):
                with self.subTest(done=done, position=position):
                    self.ran_file.write_text('')
                    record = self._open_after(done)
                    # Both orders of the two writes a stop can fall between.
                    sup_mod._store_record_position(
                        str(self.state_dir), TID, position)
                    spawn_phase, _fin = self._dispatch(self._sup())
                    self.assertEqual(len(self._ran()), total - done)
                    self.assertEqual(
                        [c[0][1] for c in spawn_phase.call_args_list],
                        ['STEP_4_5'])
                    self.assertIsNone(
                        post_dispatch.open_for(self.state_dir, TID))
                    self.assertEqual(record['step'], 'STEP_4')

    def test_with_no_record_the_stored_position_is_dispatched_as_before(self):
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4')
        spawn_phase, _fin = self._dispatch(self._sup())
        self.assertEqual(self._ran(), [])
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')

    def test_a_missing_script_entry_on_restart_is_the_gate_stop(self):
        self._open_after(0)
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_5')
        (self.stub_lib / 'outcome-label-check.sh').write_text(
            '#!/usr/bin/env bash\necho "usage: old <tid>" >&2\nexit 2\n')
        with mock.patch.object(sup_mod, '_notify_gate_stop'):
            spawn_phase, finalize = self._dispatch(self._sup())
        spawn_phase.assert_not_called()
        self.assertEqual(
            finalize.call_args[0][3],
            orchestration.GATE_STOP_ROUTER_STEP_UNAVAILABLE)
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))

    def test_once_the_entry_is_there_the_stopped_ticket_runs_every_item(self):
        # M1: a stop at a missing entry loses nothing. The scripts are
        # updated, the ticket is dispatched again, and `implement-complete`
        # fires before verify is spawned.
        good = (self.stub_lib / 'outcome-label-check.sh').read_text()
        (self.stub_lib / 'outcome-label-check.sh').write_text(
            '#!/usr/bin/env bash\necho "usage: old <tid>" >&2\nexit 2\n')
        with mock.patch.object(sup_mod, '_notify_gate_stop'):
            spawn_phase, _i, _f = self._reap(self._sup(), 'STEP_4',
                                             'IMPLEMENT')
        spawn_phase.assert_not_called()
        (self.stub_lib / 'outcome-label-check.sh').write_text(good)
        spawn_phase, _fin = self._dispatch(self._sup())
        names = [line.split()[0] for line in self._ran()]
        self.assertEqual(names, [
            'flow-run.sh' if i['kind'] == 'flow_trigger' else i['name']
            for i in post_dispatch.plan_items(self._table(), 'STEP_4')])
        self.assertEqual([c[0][1] for c in spawn_phase.call_args_list],
                         ['STEP_4_5'])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_a_blocking_failure_on_restart_stops_and_keeps_the_record(self):
        self._open_after(0)
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_5')
        blocked = orchestration.StepResult('bash', FAILED, 'no', True, 1)
        with mock.patch.object(post_dispatch, 'run_pending',
                               return_value=[blocked]), \
                mock.patch.object(sup_mod, '_notify_gate_stop'):
            spawn_phase, finalize = self._dispatch(self._sup())
        spawn_phase.assert_not_called()
        self.assertEqual(finalize.call_args[0][3],
                         orchestration.GATE_STOP_POST_DISPATCH_BLOCKED)
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))

    def _fence(self, generation):
        (self.state_dir / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': generation}))

    def test_a_record_the_fence_supersedes_fires_nothing(self):
        # M2: an inspector worker (a later generation) was killed, so the
        # fence now supersedes the record's generation. `flow.sh` would
        # refuse the trigger; the record is closed and says so instead.
        self._open_after(2)                     # generation 1
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_5')
        self._fence(2)
        spawn_phase, _fin = self._dispatch(self._sup())
        self.assertEqual(self._ran(), [])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        self.assertRegex(
            self.log_file.read_text(),
            r'\|META\|post-dispatch\|warn\|stale record of STEP_4 gen=1 '
            r'closed: generation 1 is superseded \(fence at 2\); not run: '
            r'.*implement-complete')
        # The stored position is dispatched; the phase is not run again.
        self.assertEqual([c[0][1] for c in spawn_phase.call_args_list],
                         ['STEP_4_5'])

    def test_an_older_fence_does_not_make_a_record_stale(self):
        self._open_after(0)                     # generation 1
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_5')
        self._fence(0)
        self._dispatch(self._sup())
        self.assertTrue(any('implement-complete' in line
                            for line in self._ran()))

    def test_an_unreadable_fence_fires_nothing(self):
        self._open_after(0)
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_5')
        (self.state_dir / f'{TID}-fence').write_text('{not json')
        self._dispatch(self._sup())
        self.assertEqual(self._ran(), [])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_a_record_of_a_ticket_that_moved_on_fires_nothing(self):
        self._open_after(0)
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_5')
        spawn_phase, _fin = self._dispatch(self._sup())
        self.assertEqual(self._ran(), [])
        self.assertIn('the ticket is at STEP_5', self.log_file.read_text())
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_an_old_record_fires_nothing(self):
        record = self._open_after(0)
        record['opened_at'] = '2020-01-01T00:00:00Z'
        post_dispatch._write(str(self.state_dir), TID, record)
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_5')
        self._dispatch(self._sup())
        self.assertEqual(self._ran(), [])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))


# ── Slice 4: the manual router's order, and the verify refresh ──────────────

SKILL_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-auto'
              / 'SKILL.md')

# What each STEP_4 item looks like in the manual router's text.
_ROUTER_TEXT = {
    'outcome-label-check.sh': 'outcome-label-check.sh',
    'planned-feedback-write.sh': 'planned-feedback-write.sh',
    'inspector': 'router-step.sh inspector IMPLEMENT',
    'implement-complete': '" implement-complete',
}


class ManualRouterOrderTest(_Base):
    """Design D5: fleetd runs STEP_4's items in the manual router's order."""

    def _router_order(self):
        text = SKILL_PATH.read_text()
        start = text.index('\n### STEP_4 ')
        section = text[start:text.index('\n### STEP_4_5 ', start)]
        section = section[section.index('After implement completes'):]
        found = {name: section.index(needle)
                 for name, needle in _ROUTER_TEXT.items()}
        return sorted(found, key=found.get)

    def _table_order(self):
        names = []
        for item in orchestration.orchestration_items(
                self._table(), 'STEP_4', 'post_dispatch'):
            name = (item.get('script') or item.get('trigger')
                    or item.get('kind'))
            if name in _ROUTER_TEXT:
                names.append(name)
        return names

    def test_the_table_lists_the_items_in_the_router_s_order(self):
        self.assertEqual(self._router_order(),
                         ['outcome-label-check.sh',
                          'planned-feedback-write.sh', 'inspector',
                          'implement-complete'])
        self.assertEqual(self._table_order(), self._router_order())

    def test_the_trigger_is_the_one_item_after_the_inspector(self):
        after = [i['name'] for i in post_dispatch.plan_items(
            self._table(), 'STEP_4') if i['after_inspector']]
        self.assertEqual(after, ['implement-complete'])

    def test_one_reap_runs_them_in_that_order(self):
        self._reap(self._sup(), 'STEP_4', 'IMPLEMENT')
        self.assertEqual([line.split()[0] for line in self._ran()],
                         ['outcome-label-check.sh',
                          'planned-feedback-write.sh', 'flow-run.sh'])


class VerifyRefreshTest(_Base):
    """Task 4.2: `return-completeness-check.sh --refresh` after VERIFY."""

    def test_the_refresh_runs_before_the_review_is_spawned(self):
        sup = self._sup()
        seen = {}
        real = sup._dispatch_step_locked

        def spy(tid, step_id, *a, **kw):
            seen.setdefault(step_id, list(self._ran()))
            return real(tid, step_id, *a, **kw)
        with mock.patch.object(sup, '_dispatch_step_locked',
                               side_effect=spy):
            spawn_phase, _iter, _fin = self._reap(sup, 'STEP_4_5', 'VERIFY')
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_6')
        self.assertEqual(seen['STEP_4_6'],
                         [f'return-completeness-check.sh {TID} --refresh'])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    def test_a_failed_verify_runs_no_refresh(self):
        # The retry goes back to implement; the refresh follows the verify
        # that passes.
        self._reap(self._sup(), 'STEP_4_5', 'VERIFY', verdict='FAIL',
                   exit_code=1)
        self.assertEqual(self._ran(), [])


class StaleFailIsRefreshedTest(unittest.TestCase):
    """The real script: implement left two boxes for verify (FAIL); verify
    ticked them; the item fleetd runs writes the PASS that supersedes it."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = Path(self._tmp.name)
        self.state = root / 'state'
        self.state.mkdir()
        self.repos = root / 'repos'
        self.change = (self.repos / 'app' / 'openspec' / 'changes'
                       / f'{TID.lower()}--fix-thing')
        self.change.mkdir(parents=True)
        self.log = root / 'logs' / f'{TID}-pipeline.log'
        self.log.parent.mkdir()
        self.log.write_text('')
        self.lib = _hermetic.CHECKOUT_LIB

    def _tasks(self, *boxes):
        (self.change / 'tasks.md').write_text(
            ''.join(f'- [{b}] 1.{n} task\n' for n, b in enumerate(boxes)))

    def _ctx(self):
        ctx = {'tid': TID, 'LOG_FILE': str(self.log),
               'REPOS_ROOT': str(self.repos),
               'cwd': str(self.log.parent.parent)}
        source = dict(os.environ)
        source.pop('HB_LOG_FILE', None)
        ctx['env'] = orchestration.build_item_env(ctx, environ=source)
        return ctx

    def _verdicts(self):
        out = []
        for line in self.log.read_text().splitlines():
            if '"verifier":"return_completeness"' in line:
                out.append(json.loads(line[line.index('{'):])['verdict'])
        return out

    def _run_item(self):
        table = phase_mod.DispatchTable.load(TABLE_PATH)
        record = post_dispatch.open_record(
            str(self.state), TID, 'STEP_4_5', 1, 'STEP_4_6', table,
            log_file=str(self.log))
        self.assertEqual([i['name'] for i in record['items']],
                         ['return-completeness-check.sh'])
        return post_dispatch.run_pending(
            str(self.state), record, table, self._ctx(), lib_dir=self.lib)

    def test_a_stale_fail_becomes_a_pass_before_pr_review(self):
        import subprocess
        self._tasks('x', 'x', ' ', ' ')
        first = subprocess.run(
            ['bash', str(self.lib / 'return-completeness-check.sh'), TID,
             '--repos-root', str(self.repos), '--log-file', str(self.log)],
            capture_output=True, text=True, env=self._ctx()['env'])
        self.assertEqual(first.returncode, 1, first.stderr)
        self.assertEqual(self._verdicts(), ['FAIL'])
        self._tasks('x', 'x', 'x', 'x')         # verify ticked them
        results = self._run_item()
        self.assertEqual([r.status for r in results], [OK], results)
        self.assertEqual(self._verdicts(), ['FAIL', 'PASS'])
        self.assertIsNone(post_dispatch.open_for(self.state, TID))

    def test_boxes_still_open_keep_the_fail_and_the_step_goes_on(self):
        import subprocess
        self._tasks('x', ' ')
        subprocess.run(
            ['bash', str(self.lib / 'return-completeness-check.sh'), TID,
             '--repos-root', str(self.repos), '--log-file', str(self.log)],
            capture_output=True, text=True, env=self._ctx()['env'])
        results = self._run_item()
        self.assertEqual(self._verdicts(), ['FAIL', 'FAIL'])
        # Not blocking: the verdict gate at PR review is what stops it.
        self.assertIsNone(post_dispatch.blocking_failure(results))

    def test_nothing_is_written_when_the_latest_result_passes(self):
        self._tasks('x')
        results = self._run_item()
        self.assertEqual([r.status for r in results], [OK], results)
        self.assertEqual(self._verdicts(), [])


if __name__ == '__main__':
    unittest.main()
