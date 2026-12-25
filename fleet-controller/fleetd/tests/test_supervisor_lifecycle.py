"""Supervisor tests on a worker's life (adoption, kill, reap, exit) and on
what the HTTP handlers do with a request body.

`test_supervisor.py` is not to grow; tests of these paths go here. No test
starts fleetd, and no test signals a process it did not start itself.
"""
import contextlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import gate_hold  # noqa: E402
from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.supervisor import Supervisor  # noqa: E402


PIPELINE_LIB = (Path(__file__).resolve().parents[3]
                / 'ticket-auto-pipeline' / 'lib')


def _iso(delta_secs=0):
    return (datetime.now(timezone.utc) + timedelta(seconds=delta_secs)
            ).strftime('%Y-%m-%dT%H:%M:%SZ')


def _own_sleeper(marker):
    """A process of this test that leads its own group, as a worker does.
    Its exit is taken as it comes, so a killed one never reads as alive."""
    proc = subprocess.Popen(
        [sys.executable, '-c', f'import time; time.sleep(60)  # {marker}'],
        start_new_session=True)
    threading.Thread(target=proc.wait, daemon=True).start()
    return proc


def _end(proc):
    if proc.poll() is None:
        proc.kill()
    proc.wait(timeout=5)


class _StateDirTest(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state = Path(self._tmp.name)
        self.addCleanup(self._tmp.cleanup)

    def _supervisor(self, **kw):
        sup = Supervisor(state_dir=str(self.state),
                         pidfile=str(self.state / 'test.pid'),
                         spawn_enabled=True, max_concurrent=3, **kw)
        sup.acquire_lock()
        self.addCleanup(sup.release_lock)
        return sup


class AdoptedKillOwnershipTest(_StateDirTest):
    """The check before an adopted worker is signalled reads the run
    record's start ticks, as the check at adoption does."""

    def _record(self, tid, pid, ticks, started_at):
        (self.state / f'{tid}-run.json').write_text(json.dumps({
            'tid': tid, 'pid': str(pid), 'generation': 1,
            'started_at': started_at, 'reason': 'test',
            'start_ticks': str(ticks)}))

    def test_matching_ticks_allow_the_kill_on_a_stepped_clock(self):
        sleeper = _own_sleeper('TST-K1')
        self.addCleanup(_end, sleeper)
        self._record('TST-K1', sleeper.pid,
                     sup_mod._pid_start_time(sleeper.pid), _iso(60))
        sup = self._supervisor()
        sup.scan_workers(verify_ownership=True)
        self.assertIsNotNone(sup._children.get('TST-K1'))
        result = sup.kill_worker('TST-K1', grace_secs=0.3)
        self.assertTrue(result.success, result.error)
        self.assertNotEqual(result.method, 'cooperative')

    def test_other_ticks_keep_the_cooperative_stop_only(self):
        """A guard: a record whose ticks are not the live process's gives
        no signal on a clock that does not vouch for it."""
        sleeper = _own_sleeper('TST-K2')
        self.addCleanup(_end, sleeper)
        ticks = sup_mod._pid_start_time(sleeper.pid)
        self._record('TST-K2', sleeper.pid, ticks, _iso(0))
        sup = self._supervisor()
        sup.scan_workers(verify_ownership=True)
        self.assertIsNotNone(sup._children.get('TST-K2'))
        # After adoption the record no longer vouches for the process.
        self._record('TST-K2', sleeper.pid, ticks + 7, _iso(60))
        sup._children.get('TST-K2')['started_at'] = _iso(60)
        result = sup.kill_worker('TST-K2', grace_secs=0.3)
        self.assertFalse(result.success)
        self.assertIn('escalation withheld', result.error)
        self.assertIsNone(sleeper.poll())


class DispatchBodyDryRunTest(_StateDirTest):
    """POST /dispatch: `dry_run` is a JSON boolean, read as `resume` is."""

    def _dispatch(self, data):
        sup = Supervisor(state_dir=str(self.state),
                         pidfile=str(self.state / 'test.pid'))
        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        sent = []
        handler._send_json = lambda code, body: sent.append((code, body))
        handler._require_epic_id = lambda: data
        handler.supervisor = sup
        with mock.patch.object(sup, 'dispatch_epic',
                               return_value={'queued': []}) as run:
            handler._handle_dispatch()
        self.assertEqual(len(sent), 1)
        return sent[0][0], sent[0][1], run.call_args_list

    def test_a_true_value_that_is_no_boolean_is_refused(self):
        """README: "`dry_run: true` reports what would be queued". A text
        or a number is no boolean; nothing is dispatched for it."""
        for value in ('false', 'true', 1, [0], {'a': 1}):
            with self.subTest(dry_run=value):
                status, body, calls = self._dispatch(
                    {'epic_id': 'INIT-4', 'dry_run': value})
                self.assertEqual(status, 400)
                self.assertIn('dry_run', body['error'])
                self.assertEqual(calls, [])

    def test_a_boolean_or_absent_value_is_passed_on(self):
        for data, want in (({'dry_run': True}, True),
                           ({'dry_run': False}, False),
                           ({'dry_run': None}, False),
                           ({'dry_run': 0}, False),
                           ({'dry_run': ''}, False),
                           ({'dry_run': []}, False),
                           ({'dry_run': {}}, False),
                           ({'resume': []}, False),
                           ({'resume': {}}, False),
                           ({}, False)):
            with self.subTest(data=data):
                status, _body, calls = self._dispatch(
                    dict(data, epic_id='INIT-4'))
                self.assertEqual(status, 200)
                self.assertEqual(calls, [mock.call(
                    'INIT-4', dry_run=want, resume=False)])


class CircuitBreakerDistinctTicketsTest(_StateDirTest):
    """The breaker is for a fault of the whole fleet: "not an isolated bad
    ticket, which the per-tid restart cap already bounds" (its docstring)."""

    def setUp(self):
        super().setUp()
        patch = mock.patch.dict(os.environ, {
            'FLEET_DETERMINISTIC_FAILURE_SECS': '30',
            'FLEET_DETERMINISTIC_FAILURE_COUNT': '3'})
        patch.start()
        self.addCleanup(patch.stop)
        self.sup = Supervisor(state_dir=str(self.state),
                              pidfile=str(self.state / 'test.pid'),
                              spawn_enabled=True)

    def _fast_failure(self, tid):
        self.sup._update_circuit_breaker(
            tid, {'started_at': datetime.now(timezone.utc).isoformat()},
            1, 'exit')

    def test_one_ticket_that_fails_fast_three_times_does_not_trip(self):
        for _ in range(3):
            self._fast_failure('TST-CB1')
        self.assertFalse(self.sup._circuit_breaker_tripped)
        self.assertTrue(self.sup._spawn_enabled)

    def test_three_tickets_trip_with_a_repeat_between_them(self):
        for tid in ('TST-CB1', 'TST-CB1', 'TST-CB2', 'TST-CB1'):
            self._fast_failure(tid)
        self.assertFalse(self.sup._circuit_breaker_tripped)
        self._fast_failure('TST-CB3')
        self.assertTrue(self.sup._circuit_breaker_tripped)
        self.assertFalse(self.sup._spawn_enabled)
        for tid in ('TST-CB1', 'TST-CB2', 'TST-CB3'):
            self.assertIn(tid, self.sup._circuit_breaker_reason)


class ManifestReadWhyTest(_StateDirTest):
    """The manifest reader says whether there is no manifest or the read
    failed; the caller that must not act on a cancelled ticket needs it."""

    def _manifest(self, text=None, tid='TST-M1'):
        base = self.state / '.ticket-auto' / 'initiatives'
        (base / '_index').mkdir(parents=True, exist_ok=True)
        (base / '_index' / f'{tid}.initiative').write_text('INIT-1\n')
        folder = base / 'INIT-1' / 'tickets' / tid / 'planner'
        folder.mkdir(parents=True, exist_ok=True)
        if text is not None:
            (folder / 'manifest.json').write_text(text)
        return folder / 'manifest.json'

    def _why(self, tid='TST-M1'):
        return gate_hold._read_ticket_manifest_why(
            tid, lib_dir=str(PIPELINE_LIB), repos_root=str(self.state))

    def test_a_manifest_is_returned_with_no_reason(self):
        self._manifest('{"stage": "Canceled"}')
        self.assertEqual(self._why(), ({'stage': 'Canceled'}, ''))

    def test_no_index_and_no_file_are_absent(self):
        self.assertEqual(self._why(), (None, gate_hold.MANIFEST_ABSENT))
        self._manifest()
        self.assertEqual(self._why(), (None, gate_hold.MANIFEST_ABSENT))

    def test_a_file_that_is_there_and_refused_is_unusable(self):
        path = self._manifest('{"stage": ')
        manifest, why = self._why()
        self.assertIsNone(manifest)
        self.assertTrue(why.startswith(gate_hold.MANIFEST_UNUSABLE), why)
        path.unlink()
        target = self.state / 'elsewhere.json'
        target.write_text('{"stage": "Ready"}')
        path.symlink_to(target)
        manifest, why = self._why()
        self.assertIsNone(manifest)
        self.assertTrue(why.startswith(gate_hold.MANIFEST_UNUSABLE), why)

    def test_a_helper_that_does_not_answer_is_a_failed_read(self):
        self._manifest('{"stage": "Ready"}')
        with mock.patch.object(
                gate_hold._helper, 'run_helper',
                side_effect=subprocess.TimeoutExpired('bash', 10)):
            self.assertEqual(self._why(), (None, 'not asked: timeout'))

    def test_the_plain_reader_is_unchanged(self):
        self._manifest('{"stage": "Ready"}')
        self.assertEqual(gate_hold._read_ticket_manifest(
            'TST-M1', lib_dir=str(PIPELINE_LIB),
            repos_root=str(self.state)), {'stage': 'Ready'})
        self.assertIsNone(gate_hold._read_ticket_manifest(
            'TST-M2', lib_dir=str(PIPELINE_LIB),
            repos_root=str(self.state)))


class SupersedeCheckManifestTest(_StateDirTest):
    """`orchestration.superseded_reason`: "A check that cannot answer
    counts as superseded: no call is made." The check asked before an item
    that acts outside fleetd treats a manifest it could not ask for that
    way; a ticket with no manifest goes on."""

    RECORD = {'generation': 1, 'step': 'STEP_4_6', 'next_step': 'STEP_5',
              'env_file': '', 'log_file': ''}

    def setUp(self):
        super().setUp()
        self.sup = Supervisor(state_dir=str(self.state),
                              pidfile=str(self.state / 'test.pid'))
        for target, name, value in (
                (sup_mod, '_store_get_position', None),
                (sup_mod._post_dispatch_mod, 'stale_reason', ''),
                (sup_mod, '_collect_stop_pinned_tids', set())):
            patch = mock.patch.object(target, name, return_value=value)
            patch.start()
            self.addCleanup(patch.stop)

    def _ask(self, why, strict):
        with mock.patch.object(sup_mod._gate_hold_mod,
                               '_read_ticket_manifest', return_value=None), \
             mock.patch.object(sup_mod._gate_hold_mod,
                               '_read_ticket_manifest_why',
                               return_value=(None, why)):
            return self.sup._record_stale_reason(
                'TST-S1', dict(self.RECORD), strict=strict)

    def test_a_read_that_was_not_made_stops_the_strict_check_only(self):
        self.assertIn('manifest', self._ask('not asked: timeout', True))
        self.assertEqual(self._ask('not asked: timeout', False), '')

    def test_no_manifest_and_an_unusable_file_go_on(self):
        self.assertEqual(self._ask(gate_hold.MANIFEST_ABSENT, True), '')
        self.assertEqual(self._ask('unusable: malformed', True), '')

    def test_a_cancel_seen_by_the_second_read_counts(self):
        with mock.patch.object(sup_mod._gate_hold_mod,
                               '_read_ticket_manifest', return_value=None), \
             mock.patch.object(sup_mod._gate_hold_mod,
                               '_read_ticket_manifest_why',
                               return_value=({'stage': 'Canceled'}, '')):
            self.assertEqual(self.sup._record_stale_reason(
                'TST-S1', dict(self.RECORD), strict=True),
                'the ticket is cancelled')

    def test_the_off_lock_items_get_the_strict_check(self):
        seen = {}

        def _run(state_dir, record, table, ctx, **kwargs):
            seen['answer'] = ctx['superseded']()
            return []

        with mock.patch.object(sup_mod._post_dispatch_mod, 'open_for',
                               return_value=dict(self.RECORD)), \
             mock.patch.object(sup_mod._post_dispatch_mod, 'run_pending',
                               _run), \
             mock.patch.object(self.sup, '_post_dispatch_ctx',
                               return_value={}), \
             mock.patch.object(sup_mod._gate_hold_mod,
                               '_read_ticket_manifest', return_value=None), \
             mock.patch.object(sup_mod._gate_hold_mod,
                               '_read_ticket_manifest_why',
                               return_value=(None, 'not asked: timeout')):
            self.sup._run_offlock_job({'tid': 'TST-S1', 'table': {},
                                       'log_file': ''})
        self.assertIn('manifest', seen['answer'])


if __name__ == '__main__':
    unittest.main()


_LEADER_WITH_A_DEAF_MEMBER = """
import os, signal, sys, time
pid = os.fork()
if pid == 0:
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    time.sleep(120)
    os._exit(0)
sys.stdout.write(str(pid) + chr(10))
sys.stdout.flush()
time.sleep(120)
"""


class KillStopsTheWholeGroupTest(_StateDirTest):
    """A kill ends every process of the worker's group, also one that
    outlives the group's leader."""

    def _group(self):
        proc = subprocess.Popen(
            [sys.executable, '-c', _LEADER_WITH_A_DEAF_MEMBER],
            start_new_session=True, stdout=subprocess.PIPE, text=True)
        threading.Thread(target=proc.wait, daemon=True).start()

        def _cleanup():
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                pass
            proc.stdout.close()
        self.addCleanup(_cleanup)
        member = int(proc.stdout.readline())
        return proc, member

    @staticmethod
    def _gone(pid):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
            if spawn_backend._is_zombie(pid):
                return True
            time.sleep(0.05)
        return False

    def test_a_member_that_outlives_the_leader_is_stopped(self):
        proc, member = self._group()
        result = sup_mod.kill_worker('TST-G1', proc.pid, 1, str(self.state),
                                     grace_secs=0.3)
        self.assertTrue(result.success, result.error)
        self.assertEqual(result.method, 'SIGINT')
        self.assertTrue(self._gone(member),
                        'a process of the group lives after the kill')

    def test_a_group_whose_state_is_not_known_is_still_a_done_kill(self):
        sleeper = _own_sleeper('TST-G2')
        self.addCleanup(_end, sleeper)
        backend = spawn_backend.get()
        with mock.patch.object(backend, 'group_alive', return_value=True), \
                mock.patch.object(backend, 'signal_leaderless_group',
                                  create=True, return_value=True) as sent:
            result = sup_mod.kill_worker('TST-G2', sleeper.pid, 1,
                                         str(self.state), grace_secs=0.2)
        self.assertTrue(result.success, result.error)
        self.assertEqual(result.method, 'SIGINT')
        self.assertEqual([c.args[1] for c in sent.call_args_list],
                         [signal.SIGTERM, signal.SIGKILL])


class LeaderlessGroupSignalTest(unittest.TestCase):
    """The backend signals a group only when its leader is gone."""

    def test_a_group_with_a_live_leader_is_not_signalled(self):
        sleeper = _own_sleeper('TST-G3')
        self.addCleanup(_end, sleeper)
        backend = spawn_backend.LocalBackend()
        self.assertFalse(
            backend.signal_leaderless_group(sleeper.pid, signal.SIGKILL))
        self.assertIsNone(sleeper.poll())

    def test_own_group_and_low_ids_are_never_signalled(self):
        backend = spawn_backend.LocalBackend()
        with mock.patch.object(spawn_backend.os, 'killpg') as killpg:
            for pgid in (0, 1, os.getpgrp(), 'x', None):
                self.assertFalse(
                    backend.signal_leaderless_group(pgid, signal.SIGKILL))
        killpg.assert_not_called()

    def test_the_interface_default_sends_nothing(self):
        with mock.patch.object(spawn_backend.os, 'killpg') as killpg:
            self.assertFalse(spawn_backend.SpawnBackend()
                             .signal_leaderless_group(4242, signal.SIGKILL))
        killpg.assert_not_called()


class UnreadableStopFileTest(_StateDirTest):
    """A stop file that cannot be read pins nothing, as before, and is
    said once: one stderr line and one notice per file."""

    def setUp(self):
        super().setUp()
        sup_mod._stop_unreadable_reset()
        self.addCleanup(sup_mod._stop_unreadable_reset)

    def _pins(self):
        with mock.patch('sys.stderr') as err:
            pins = sup_mod._collect_stop_pins(str(self.state))
        said = ''.join(c.args[0] for c in err.write.call_args_list)
        return pins, said

    def test_the_pins_of_readable_files_are_unchanged(self):
        (self.state / 'stop-E-1.json').write_text(
            json.dumps({'tickets': ['TST-1', 'TST-2']}))
        (self.state / 'stop-E-2.json').write_text('')
        (self.state / 'stop-E-3.json').write_text('{"tickets": ["TST-')
        (self.state / 'stop-E-4.json').write_text('["TST-9"]')
        pins, said = self._pins()
        self.assertEqual(pins, {'TST-1': 'E-1', 'TST-2': 'E-1'})
        for name in ('stop-E-2.json', 'stop-E-3.json', 'stop-E-4.json'):
            self.assertEqual(said.count(name), 1, said)
        self.assertNotIn('stop-E-1.json', said)

    def test_one_line_and_one_notice_per_file(self):
        (self.state / 'stop-E-2.json').write_text('')
        self._pins()
        _, said = self._pins()
        self.assertEqual(said, '')
        sup = self._supervisor()
        with mock.patch.object(sup, '_notify_control',
                               return_value=True) as notify:
            sup.stop_file_notices()
            sup.stop_file_notices()
        self.assertEqual(notify.call_count, 1)
        self.assertIn('stop-E-2.json', notify.call_args.args[1])

    def test_a_notice_that_was_not_sent_is_tried_again(self):
        (self.state / 'stop-E-2.json').write_text('')
        self._pins()
        sup = self._supervisor()
        with mock.patch.object(sup, '_notify_control',
                               side_effect=[False, True]) as notify:
            sup.stop_file_notices()
            sup.stop_file_notices()
            sup.stop_file_notices()
        self.assertEqual(notify.call_count, 2)

    def test_a_file_that_breaks_again_is_said_again(self):
        path = self.state / 'stop-E-2.json'
        path.write_text('')
        self._pins()
        path.write_text(json.dumps({'tickets': ['TST-1']}))
        pins, said = self._pins()
        self.assertEqual((pins, said), ({'TST-1': 'E-2'}, ''))
        path.write_text('{')
        _, said = self._pins()
        self.assertEqual(said.count('stop-E-2.json'), 1)

    def test_a_name_with_other_characters_is_not_printed(self):
        (self.state / 'stop-a\nb|c.json').write_text('')
        _, said = self._pins()
        self.assertEqual(said.count('\n'), 1)
        self.assertNotIn('|', said)


class ScopedReconcileRetryTest(_StateDirTest):
    """A scoped reconcile that timed out or exited non-zero is tried again
    later, with one user too, and the exit record says it failed."""

    def setUp(self):
        super().setUp()
        self.sup = self._supervisor()
        patcher = mock.patch.object(sup_mod._helper, 'two_user',
                                    return_value=False)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _script(self, outcome):
        """The reconcile script answers `outcome`: an exit code, or
        'timeout'."""
        done = mock.Mock(returncode=0, stdout='', stderr='')
        if outcome == 'timeout':
            effect = subprocess.TimeoutExpired('bash', 120)
        else:
            done.returncode = outcome
            effect = None
        stack = contextlib.ExitStack()
        stack.enter_context(mock.patch.object(
            sup_mod._helper, 'run_helper', side_effect=effect,
            return_value=done))
        stack.enter_context(mock.patch('builtins.print'))
        return stack

    def _run(self, outcome, scope=('TST-R1',)):
        with self._script(outcome):
            return self.sup.reconcile_orphaned_tickets(
                scope_tids=None if scope is None else list(scope))

    def _exit_record(self, tid, generation):
        path = self.state / f'{tid}-gen{generation}-exit.json'
        path.write_text(json.dumps({'tid': tid, 'generation': generation,
                                    'action': None}))
        return path

    def test_a_timeout_and_a_bad_exit_keep_the_scope(self):
        self.assertFalse(self._run('timeout'))
        self.assertEqual(self.sup._reconcile_unanswered, {'TST-R1'})
        self.assertEqual(self.sup._reconcile_again_wait, 60)
        self.assertFalse(self._run(1, scope=('TST-R2',)))
        self.assertEqual(self.sup._reconcile_unanswered,
                         {'TST-R1', 'TST-R2'})
        self.assertEqual(self.sup._reconcile_again_wait, 120)

    def test_the_wait_doubles_to_its_limit(self):
        for _ in range(8):
            self._run(1)
        self.assertEqual(self.sup._reconcile_again_wait,
                         self.sup.RECONCILE_AGAIN_MAX_S)

    def test_a_good_run_keeps_nothing_and_ends_the_wait(self):
        self._run(1)
        self.assertTrue(self._run(0))
        self.assertEqual(self.sup._reconcile_unanswered, set())
        self.assertEqual(self.sup._reconcile_again_wait, 0)

    def test_a_good_run_of_another_ticket_keeps_the_failed_one(self):
        self._run(1)
        self.assertTrue(self._run(0, scope=('TST-R2',)))
        self.assertEqual(self.sup._reconcile_unanswered, {'TST-R1'})

    def test_a_failed_scan_of_everything_keeps_no_ticket(self):
        self.assertFalse(self._run(1, scope=None))
        self.assertEqual(self.sup._reconcile_unanswered, set())

    def test_the_pass_tries_again_when_it_is_time(self):
        self._run(1)
        calls = []
        with mock.patch.object(
                self.sup, 'reconcile_orphaned_tickets',
                side_effect=lambda scope_tids=None: calls.append(
                    scope_tids)):
            self.sup._reconcile_again_pass()
            self.assertEqual(calls, [])
            self.sup._reconcile_again_at = 0.0
            self.sup._reconcile_again_pass()
        self.assertEqual(calls, [['TST-R1']])

    def test_the_exit_record_says_failed_then_attempted(self):
        path = self._exit_record('TST-R1', 3)
        with self._script(1):
            self.sup._reconcile_reaped('TST-R1', 3)
        self.assertEqual(json.loads(path.read_text())['action'],
                         'reconcile-failed')
        self.assertTrue(self._run(0))
        self.assertEqual(json.loads(path.read_text())['action'],
                         'reconcile-attempted')

    def test_a_good_reconcile_records_attempted(self):
        path = self._exit_record('TST-R1', 3)
        with self._script(0):
            self.sup._reconcile_reaped('TST-R1', 3)
        self.assertEqual(json.loads(path.read_text())['action'],
                         'reconcile-attempted')


class AdoptedExitRecoveryTest(_StateDirTest):
    """The exit of an adopted worker over a log that is not terminal gets
    the notice and the scoped reconcile a reaped worker gets."""

    def setUp(self):
        super().setUp()
        self.sup = self._supervisor()
        self.notices = []
        self.scopes = []
        for patcher in (
                mock.patch.object(
                    sup_mod, '_notify_worker_event',
                    side_effect=lambda lib, state, tid, kind, detail='':
                    self.notices.append((tid, kind))),
                mock.patch.object(
                    self.sup, 'reconcile_orphaned_tickets',
                    side_effect=lambda scope_tids=None:
                    self.scopes.append(scope_tids)),
                mock.patch('builtins.print')):
            patcher.start()
            self.addCleanup(patcher.stop)

    def _adopt_exited(self, tid):
        gone = subprocess.Popen([sys.executable, '-c', 'pass'])
        gone.wait(timeout=5)
        (self.state / f'{tid}-run.json').write_text(json.dumps({
            'tid': tid, 'pid': str(gone.pid), 'generation': 2,
            'started_at': _iso(), 'reason': 'test'}))
        self.sup._children.add(tid, gone.pid, 2, adopted=True)

    def _log(self, tid, *lines):
        (self.state / f'{tid}-pipeline.log').write_text(
            ''.join(f'{_iso()}|{line}\n' for line in lines))

    def test_a_log_that_is_not_terminal_is_reconciled(self):
        self._adopt_exited('TST-X1')
        self._log('TST-X1', 'META|schema|info|1',
                  'IMPLEMENT|implement|waiting|')
        self.sup.poll_adopted_workers()
        self.assertIsNone(self.sup._children.get('TST-X1'))
        self.assertEqual(self.notices, [('TST-X1', 'non-terminal-exit')])
        self.assertEqual(self.scopes, [['TST-X1']])

    def test_a_finished_ticket_gets_neither(self):
        self._adopt_exited('TST-X2')
        self._log('TST-X2', 'META|schema|info|1',
                  'META|outcome|info|completed: merged')
        self.sup.poll_adopted_workers()
        self.assertIsNone(self.sup._children.get('TST-X2'))
        self.assertEqual((self.notices, self.scopes), ([], []))

    def test_an_open_circuit_breaker_gets_neither(self):
        self._adopt_exited('TST-X3')
        self._log('TST-X3', 'META|schema|info|1')
        self.sup._circuit_breaker_tripped = True
        self.sup.poll_adopted_workers()
        self.assertEqual((self.notices, self.scopes), ([], []))

    def test_during_an_epic_stop_the_reconcile_waits_for_its_end(self):
        self._adopt_exited('TST-X4')
        self._log('TST-X4', 'META|schema|info|1')
        self.sup._epic_stops_running = 1
        self.sup.poll_adopted_workers()
        self.assertEqual((self.notices, self.scopes), ([], []))
        self.assertEqual(self.sup._reconcile_after_stop, ['TST-X4'])


class QueueSlotsCountWorkersTest(_StateDirTest):
    """The queue pass counts workers against FLEET_MAX_CONCURRENT. The
    exporter and the observer, which fleetd also keeps in its child table,
    take no slot."""

    def _queue(self, tid):
        path = self.state / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl'
        with open(path, 'a') as f:
            f.write(json.dumps({
                'tid': tid, 'generation': 1, 'reason': 'test',
                'dispatch_type': 'initial', 'timestamp': _iso()}) + '\n')

    def _consume(self, sup):
        """The ids the queue pass started a worker for. A started worker is
        this test's own short process."""
        with mock.patch('builtins.print'):
            consumed = sup._consume_queue(
                cmd_override=[sys.executable, '-c', 'pass'])
        for tid in consumed:
            pid = sup._children.get(tid)['pid']
            try:
                os.waitpid(pid, 0)
            except OSError:
                pass
        return consumed

    def test_a_sidecar_takes_no_slot(self):
        sup = Supervisor(state_dir=str(self.state),
                         pidfile=str(self.state / 'test.pid'),
                         spawn_enabled=True, max_concurrent=1)
        sup.acquire_lock()
        self.addCleanup(sup.release_lock)
        sup._children.add(sup_mod.otel_service_id(), 999998, 1)
        sup._children.add(sup_mod.observer_service_id(), 999997, 1)
        self._queue('TST-Q1')
        self.assertEqual(self._consume(sup), {'TST-Q1'})

    def test_a_worker_takes_its_slot(self):
        sup = Supervisor(state_dir=str(self.state),
                         pidfile=str(self.state / 'test.pid'),
                         spawn_enabled=True, max_concurrent=1)
        sup.acquire_lock()
        self.addCleanup(sup.release_lock)
        sup._children.add('TST-Q0', 999998, 1)
        self._queue('TST-Q1')
        self.assertEqual(self._consume(sup), set())


class _Seen(Exception):
    """Carries the lines a classifier was given out of the reap."""

    def __init__(self, lines):
        super().__init__('seen')
        self.lines = list(lines)


class BracketSliceTest(_StateDirTest):
    """A reaped phase is judged on the lines written after its spawn, also
    when an earlier line holds a character `str.splitlines()` splits on
    and the line count taken at the spawn does not."""

    EARLIER = ('2026-01-01T00:00:00Z|META|schema|info|1\n'
               '2026-01-01T00:00:01Z|IMPLEMENT|implement|info|a\x0cb\x0cc\n'
               '2026-01-01T00:00:02Z|META|note|info|x\u2028y\n'
               '2026-01-01T00:00:03Z|META|gate-stop|fail|EARLIER_ATTEMPT\n')
    OWN = '2026-01-01T00:01:00Z|IMPLEMENT|implement|done|ok'

    def _log(self):
        log = self.state / 'TST-B1-pipeline.log'
        log.write_text(self.EARLIER)
        offset = sup_mod._count_log_lines(str(log))
        with open(log, 'a') as f:
            f.write(self.OWN + '\n')
        return str(log), offset

    def test_the_helper_cuts_at_the_counted_line(self):
        log, offset = self._log()
        self.assertEqual(offset, 4)
        all_lines = sup_mod._log_lines(log)
        self.assertNotEqual(all_lines[offset:], [self.OWN])
        self.assertEqual(sup_mod._bracket_lines(log, offset, all_lines),
                         [self.OWN])

    def test_the_helper_is_the_plain_slice_for_plain_lines(self):
        log = self.state / 'TST-B2-pipeline.log'
        log.write_text('a|1\r\nb|2\nc|3\nd|4')
        lines = sup_mod._log_lines(str(log))
        for offset in (0, 1, 3, 4, 9):
            self.assertEqual(
                sup_mod._bracket_lines(str(log), offset, lines),
                lines[offset:])

    def test_a_log_that_cannot_be_read_gives_the_plain_slice(self):
        lines = ['a', 'b', 'c']
        self.assertEqual(sup_mod._bracket_lines(
            str(self.state / 'none-pipeline.log'), 1, lines), ['b', 'c'])
        self.assertEqual(sup_mod._bracket_lines('', 1, lines), ['b', 'c'])
        self.assertEqual(sup_mod._bracket_lines('x', None, lines), lines)

    def test_the_reap_judges_the_step_on_its_own_lines(self):
        log, offset = self._log()
        sup = self._supervisor()
        entry = {'tid': 'TST-B1', 'pid': 1, 'generation': 1,
                 'step_id': 'STEP_4', 'phase': 'IMPLEMENT', 'log_file': log,
                 'hb_log_file': '', 'env_file': '', 'reason': 'test',
                 'log_line_offset': offset}

        def _classify(phase, lines, **kw):
            raise _Seen(lines)
        with mock.patch.object(sup_mod._phase_mod, 'classify_phase',
                               side_effect=_classify), \
                mock.patch.object(sup, '_spawn_record_missing',
                                  return_value=False), \
                mock.patch.object(sup, '_loop_counters', return_value={}), \
                mock.patch.object(sup, '_playwright_scrub_locked',
                                  return_value=False), \
                mock.patch.object(sup_mod, '_router_step_on',
                                  return_value=False):
            with self.assertRaises(_Seen) as seen:
                with sup._state_lock:
                    sup._advance_phase_dispatch_locked(
                        'TST-B1', entry, 0, 'exit')
        self.assertEqual(seen.exception.lines, [self.OWN])


class CostEventRunIdTest(_StateDirTest):
    """A cost event names the run its worker belongs to: the open run,
    whatever generation opened it."""

    def _log(self, *lines):
        (self.state / 'TST-C1-pipeline.log').write_text(
            ''.join(f'2026-01-01T00:00:0{i}Z|{line}\n'
                    for i, line in enumerate(lines)))

    def _run_id(self, generation):
        return sup_mod._last_run_id_for_generation(
            str(self.state), 'TST-C1', generation)

    @staticmethod
    def _run(run_id, gen):
        return 'META|run-id|info|' + json.dumps(
            {'run_id': run_id, 'gen': gen})

    def test_a_later_generation_of_an_open_run_gets_its_id(self):
        self._log('META|schema|info|1', self._run('R-1', 1),
                  'IMPLEMENT|implement|waiting|')
        self.assertEqual(self._run_id(1), 'R-1')
        self.assertEqual(self._run_id(4), 'R-1')

    def test_a_closed_run_of_another_generation_is_not_named(self):
        self._log(self._run('R-1', 1), 'META|outcome|info|completed: ok')
        self.assertIsNone(self._run_id(2))
        self.assertEqual(self._run_id(1), 'R-1')

    def test_an_open_run_after_a_closed_one(self):
        self._log(self._run('R-1', 1), 'META|outcome|info|stopped: x',
                  self._run('R-2', 2), 'VERIFY|verify|waiting|')
        self.assertEqual(self._run_id(3), 'R-2')

    def test_a_line_that_names_no_run_gives_none(self):
        self._log('META|run-id|info|not json')
        self.assertIsNone(self._run_id(1))
        self._log('META|run-id|info|{"run_id": 7, "gen": 1}')
        self.assertIsNone(self._run_id(2))

    def test_the_event_carries_the_open_run(self):
        self._log(self._run('R-1', 1), 'IMPLEMENT|implement|waiting|')
        events = []
        with mock.patch.object(sup_mod, '_append_runs_event',
                               side_effect=lambda d, e: events.append(e)):
            sup_mod._record_cost_event(str(self.state), 'TST-C1', 3,
                                       'IMPLEMENT', 0.25)
        self.assertEqual([(e['run_id'], e['gen']) for e in events],
                         [('R-1', 3)])


class PhaseRunRecordTicksTest(_StateDirTest):
    """The start ticks of an adopted worker are also found in a phase
    worker's run record (`<tid>-<phase>-run.json`), so a pid that now
    names another process reads as gone and is never signalled."""

    def _phase_record(self, tid, pid, ticks, phase='verify'):
        path = self.state / f'{tid}-{phase}-run.json'
        path.write_text(json.dumps({
            'tid': tid, 'pid': str(pid), 'generation': 1,
            'started_at': _iso(), 'reason': 'test', 'phase': phase,
            'start_ticks': str(ticks)}))
        return path

    def test_the_ticks_come_from_the_record_that_names_the_pid(self):
        self._phase_record('TST-T1', 4242, 111, phase='implement')
        self._phase_record('TST-T1', 4343, 222, phase='verify')
        state = str(self.state)
        self.assertEqual(sup_mod._record_start_ticks('TST-T1', state, 4343),
                         222)
        self.assertEqual(sup_mod._record_start_ticks('TST-T1', state, 4242),
                         111)
        self.assertIsNone(sup_mod._record_start_ticks('TST-T1', state, 1))
        self.assertIsNone(sup_mod._record_start_ticks('TST-T', state, 4343))

    def test_the_ticket_record_is_read_first(self):
        (self.state / 'TST-T2-run.json').write_text(json.dumps({
            'tid': 'TST-T2', 'pid': '4242', 'start_ticks': '5'}))
        self._phase_record('TST-T2', 4242, 6)
        self.assertEqual(
            sup_mod._record_start_ticks('TST-T2', str(self.state), 4242), 5)

    def test_a_record_of_another_ticket_is_not_used(self):
        path = self.state / 'TST-T3-verify-run.json'
        path.write_text(json.dumps({
            'tid': 'TST-T9', 'pid': '4242', 'start_ticks': '5'}))
        self.assertIsNone(
            sup_mod._record_start_ticks('TST-T3', str(self.state), 4242))

    def test_the_poll_drops_a_pid_that_is_another_process_now(self):
        other = _own_sleeper('TST-T4')
        self.addCleanup(_end, other)
        record = self._phase_record(
            'TST-T4', other.pid, sup_mod._pid_start_time(other.pid) + 7)
        sup = self._supervisor()
        sup._children.add('TST-T4', other.pid, 1, adopted=True)
        with mock.patch.object(sup_mod, '_notify_worker_event'), \
                mock.patch.object(sup, 'reconcile_orphaned_tickets'), \
                mock.patch('builtins.print'):
            sup.poll_adopted_workers()
        self.assertIsNone(sup._children.get('TST-T4'))
        self.assertFalse(record.exists())
        self.assertIsNone(other.poll())

    def test_the_poll_keeps_a_live_phase_worker(self):
        worker = _own_sleeper('TST-T5')
        self.addCleanup(_end, worker)
        record = self._phase_record(
            'TST-T5', worker.pid, sup_mod._pid_start_time(worker.pid))
        sup = self._supervisor()
        sup._children.add('TST-T5', worker.pid, 1, adopted=True)
        sup.poll_adopted_workers()
        self.assertIsNotNone(sup._children.get('TST-T5'))
        self.assertTrue(record.exists())

    def test_a_kill_does_not_signal_a_pid_that_is_another_process_now(self):
        other = _own_sleeper('TST-T6')
        self.addCleanup(_end, other)
        self._phase_record(
            'TST-T6', other.pid, sup_mod._pid_start_time(other.pid) + 7)
        with mock.patch('sys.stderr'):
            result = sup_mod.kill_worker('TST-T6', other.pid, 1,
                                         str(self.state), grace_secs=0.2)
        self.assertTrue(result.success, result.error)
        time.sleep(0.3)
        self.assertIsNone(other.poll(),
                          'a process the record does not name was signalled')


class WorkerDenyListTest(unittest.TestCase):
    """FLEET_WORKER_DISALLOWED_TOOLS reaches the worker whenever it is
    set, also when CLAUDE_CMD names a permission mode of its own."""

    DENY = 'Bash(sudo:*),Bash(rm -rf:*)'

    def setUp(self):
        for patcher in (
                mock.patch.object(sup_mod, 'FLEET_WORKER_DISALLOWED_TOOLS',
                                  self.DENY),
                mock.patch.object(sup_mod, '_DENY_LIST_SAID', False,
                                  create=True)):
            patcher.start()
            self.addCleanup(patcher.stop)

    def _cmd(self, claude_cmd):
        with mock.patch('sys.stderr') as err:
            cmd = sup_mod._build_worker_cmd('TST-D1', claude_cmd=claude_cmd)
        said = ''.join(c.args[0] for c in err.write.call_args_list)
        return cmd, said

    def _deny(self, cmd):
        return [cmd[i + 1] for i, a in enumerate(cmd)
                if a in ('--disallowedTools', '--disallowed-tools')]

    def test_the_list_is_passed_with_fleetd_s_own_mode(self):
        cmd, said = self._cmd('claude')
        self.assertEqual(self._deny(cmd), [self.DENY])
        self.assertIn('--permission-mode', cmd)
        self.assertEqual(said, '')

    def test_the_list_is_passed_when_the_command_names_a_mode(self):
        for own in ('claude --permission-mode acceptEdits',
                    'claude --dangerously-skip-permissions'):
            with self.subTest(own=own):
                cmd, said = self._cmd(own)
                self.assertEqual(self._deny(cmd), [self.DENY])
                self.assertEqual(cmd.count('--permission-mode'),
                                 own.count('--permission-mode'))
                self.assertEqual(said, '')

    def test_a_command_with_its_own_list_keeps_it_and_is_said_once(self):
        for flag in ('--disallowedTools', '--disallowed-tools'):
            with self.subTest(flag=flag):
                sup_mod._DENY_LIST_SAID = False
                own = f'claude --permission-mode acceptEdits {flag} WebFetch'
                cmd, said = self._cmd(own)
                self.assertEqual(self._deny(cmd), ['WebFetch'])
                self.assertEqual(said.count('FLEET_WORKER_DISALLOWED_TOOLS'),
                                 1)
                self.assertNotIn(self.DENY, said)
                _, again = self._cmd(own)
                self.assertEqual(again, '')

    def test_no_setting_no_list(self):
        with mock.patch.object(sup_mod, 'FLEET_WORKER_DISALLOWED_TOOLS', ''):
            cmd, said = self._cmd('claude --permission-mode acceptEdits')
        self.assertEqual((self._deny(cmd), said), ([], ''))


class HoldReleaseStartTest(_StateDirTest):
    """What follows the release of a hold when fleetd is not managed: a
    hold the gate released now queues one start; a hold a tracker comment
    released queues none and tells the person to resume. The decision is
    canned here and the start rule is open; `GateReleaseStartRuleTest`
    asks the rule with a real manifest and log."""

    HOLD_ID = 'hold:TST-H1:g1:a0'

    def _pass(self, kind, exit_code, released=1, queue_fails=False,
              reason='complex-ticket', twice=False):
        gate = sup_mod._gate_hold_mod
        row = {'tid': 'TST-H1', 'hold_kind': kind, 'hold_id': self.HOLD_ID,
               'hold_reason': reason, 'position': 'STEP_3_5',
               'held_at': _iso(), 'hold_generation': 1}
        decision = gate.GateHoldDecision(
            gate.RELEASE, 'TST-H1', 1, exit_code, '', 'STEP_3_5', 'ok',
            self.HOLD_ID, 1)
        sup = self._supervisor()
        self.notices = []
        held = [[row]]
        release = mock.Mock(side_effect=lambda *a: (
            held.__setitem__(0, []) if released else None) or released)
        with contextlib.ExitStack() as stack:
            for target, name, value in (
                    (sup_mod, '_store_held_tickets', lambda *_: held[0]),
                    (sup_mod, '_store_release_hold', release),
                    (sup_mod._phase_mod.DispatchTable, 'load',
                     lambda *a, **k: object()),
                    (gate, 'reconcile_hold', lambda *a, **k: decision),
                    (gate, 'clear_needs_info_on_release',
                     lambda *a, **k: 'absent'),
                    (gate, '_emit_human_hold_released', lambda *a: True),
                    (sup, '_gate_start_refusal', lambda *a: ''),
                    (sup, '_notify_control',
                     lambda thread, text: self.notices.append(
                         (thread, text)) or True)):
                stack.enter_context(mock.patch.object(target, name, value))
            if queue_fails:
                stack.enter_context(mock.patch.object(
                    sup_mod, '_queue_append_entry',
                    side_effect=OSError('disk full')))
            stack.enter_context(mock.patch('sys.stderr'))
            sup._hold_reconcile_pass()
            if twice:
                held[0] = [row]
                sup._hold_reconcile_pass()
        self.release = release
        entries, _bad = sup_mod._parse_queue_with_malformed(str(self.state))
        return [e for e in entries if e.get('tid') == 'TST-H1']

    def test_a_gate_release_queues_exactly_one_start(self):
        gate = sup_mod._gate_hold_mod
        entries = self._pass('gate', gate.GATE_ENTRY_PASS)
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0]['reason'], 'hold-released')
        self.assertNotIn('by', entries[0])
        self.assertEqual(self.release.call_count, 1)
        self.assertEqual(self.notices, [])

    def test_a_reapprove_gate_release_queues_one_start(self):
        gate = sup_mod._gate_hold_mod
        entries = self._pass('gate', gate.GATE_ENTRY_PASS,
                             reason='reapprove-needs-human')
        self.assertEqual(len(entries), 1)

    def test_a_second_pass_adds_no_second_start(self):
        gate = sup_mod._gate_hold_mod
        entries = self._pass('gate', gate.GATE_ENTRY_PASS, released=None,
                             twice=True)
        self.assertEqual(len(entries), 1)

    def test_a_tracker_comment_release_queues_no_start(self):
        entries = self._pass('human', None)
        self.assertEqual(entries, [])
        self.assertEqual(self.release.call_count, 1)
        self.assertEqual(len(self.notices), 1)
        thread, text = self.notices[0]
        self.assertEqual(thread, 'TST-H1')
        self.assertIn('--resume', text)
        self.assertIn('TST-H1', text)

    def test_a_comment_release_the_store_did_not_take_sends_no_notice(self):
        self.assertEqual(self._pass('human', None, released=None), [])
        self.assertEqual(self.notices, [])

    def test_a_release_with_no_gate_run_now_queues_no_start(self):
        # The ticket's own run passed the gate (a person resumed it by
        # hand): that run goes on, a second start would run beside it.
        self.assertEqual(self._pass('gate', None), [])
        self.assertEqual(self.release.call_count, 1)

    def test_a_queue_that_cannot_be_written_still_releases(self):
        gate = sup_mod._gate_hold_mod
        self.assertEqual(
            self._pass('gate', gate.GATE_ENTRY_PASS, queue_fails=True), [])
        self.assertEqual(self.release.call_count, 1)


_PASSING_GATE_SH = """#!/usr/bin/env bash
# Stands in for gate-check.sh: the gate passes. What is asked afterwards
# (the manifest, the log's mode, the open questions) is read for real.
step=gate
[ "$5" != "reapprove" ] || step=reapprove
echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)|GATE|$step|done|passed" >> "$2"
exit 0
"""


class GateReleaseStartRuleTest(unittest.TestCase):
    """Which gate release is followed by a start, with a real store, a real
    manifest and a real log: a person's approval, or the policy approval of
    a ticket in mode `auto`, of a ticket fleetd started before, with no
    question to a person open. Anything else is released as before, gets
    no start and one notice that names the resume."""

    TID = 'TST-G1'

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.state = root / 'state'
        self.state.mkdir()
        repos = root / 'repos'
        index = repos / '.ticket-auto' / 'initiatives' / '_index'
        index.mkdir(parents=True)
        (index / f'{self.TID}.initiative').write_text('INIT-1\n')
        self.manifest = (repos / '.ticket-auto' / 'initiatives' / 'INIT-1'
                         / 'tickets' / self.TID / 'planner' / 'manifest.json')
        self.manifest.parent.mkdir(parents=True)
        lib = root / 'lib'
        lib.mkdir()
        for item in PIPELINE_LIB.iterdir():
            if item.name != 'gate-check.sh':
                (lib / item.name).symlink_to(item)
        (lib / 'gate-check.sh').write_text(_PASSING_GATE_SH)
        env = mock.patch.dict(os.environ, {
            'FLEET_PIPELINE_LOG_DIR': str(self.state),
            'REPOS_ROOT': str(repos), 'CLAUDE_SKILLS_LIB': str(lib),
            'FLEET_GATE_HOLD_NOTIFY': 'false'})
        env.start()
        self.addCleanup(env.stop)
        for name in ('FLEET_SCRIPT_ROOT', 'FLEET_CONTROL_STATE_DIR',
                     'FLEET_WORKER_EXCHANGE_DIR', 'FLEET_CONTROL_FACTS'):
            os.environ.pop(name, None)
        self.notices = []

    def _seed(self, mode, provenance, started=True, question=False,
              approved=True, manifest=True):
        lines = ['META|schema|info|1', f'META|autonomy|info|{mode}',
                 'GATE|gate|fail|held: complex ticket']
        if question:
            lines.append('META|human-hold|waiting|' + json.dumps({
                'parse_status': 'ok', 'reason': 'x', 'blocks': 'STEP_4',
                'questions': [{'id': 'Q1', 'text': 'which?'}]}))
        (self.state / f'{self.TID}-pipeline.log').write_text(''.join(
            f'2026-09-23T00:0{i}:00Z|{line}\n'
            for i, line in enumerate(lines)))
        (self.state / f'{self.TID}-outbox.jsonl').write_text(json.dumps({
            'seq': 1, 'tid': self.TID, 'ts': '2026-09-23T00:02:00Z',
            'gen': 0, 'event': 'gate-held',
            'data': {'reason': 'complex-ticket'}}) + '\n')
        if manifest:
            self.manifest.write_text(json.dumps({
                'tid': self.TID, 'stage': 'Ready', 'approved': approved,
                'approval_provenance': provenance,
                'last_approval': {'provenance': provenance, 'at': _iso()}}))
        if started:
            (self.state / f'{self.TID}-gen1-exit.json').write_text(
                json.dumps({'tid': self.TID, 'generation': 1}))

    def _release(self):
        """Intake makes the row, the reconcile pass probes and releases.
        The queue entries of the ticket afterwards."""
        sup = Supervisor(state_dir=str(self.state),
                         pidfile=str(self.state / 'test.pid'),
                         spawn_enabled=False)
        sup.acquire_lock()
        self.addCleanup(sup.release_lock)
        state = str(self.state)
        with mock.patch.object(
                sup, '_notify_control',
                lambda thread, text: self.notices.append((thread, text))
                or True), mock.patch('sys.stderr'):
            sup._gate_hold_intake_pass()
            held = sup_mod._store_held_tickets(state)
            self.assertEqual([r['hold_kind'] for r in held], ['gate'])
            sup._hold_reconcile_pass()
            self.assertEqual(
                [r for r in sup_mod._store_held_tickets(state)
                 if r['hold_kind'] == 'gate'], [],
                'the gate hold is released in every case')
        entries, _bad = sup_mod._parse_queue_with_malformed(state)
        return [e for e in entries if e.get('tid') == self.TID]

    def _assert_no_start(self, entries, word):
        self.assertEqual(entries, [])
        self.assertEqual(len(self.notices), 1, self.notices)
        thread, text = self.notices[0]
        self.assertEqual(thread, self.TID)
        self.assertIn('--resume', text)
        self.assertIn(word, text)

    def test_a_person_s_approval_in_semi_auto_queues_one_start(self):
        self._seed('semi-auto', 'human')
        entries = self._release()
        self.assertEqual([e['reason'] for e in entries], ['hold-released'])
        self.assertEqual(self.notices, [])

    def test_a_policy_approval_in_auto_queues_one_start(self):
        self._seed('auto', 'policy')
        self.assertEqual(len(self._release()), 1)
        self.assertEqual(self.notices, [])

    def test_a_log_that_cannot_be_read_is_no_start(self):
        self._seed('semi-auto', 'human')
        sup = Supervisor(state_dir=str(self.state),
                         pidfile=str(self.state / 'test.pid'),
                         spawn_enabled=False)
        log = self.state / f'{self.TID}-pipeline.log'
        self.assertEqual(sup._gate_start_refusal(self.TID, str(log)), '')
        kept = self.state / 'kept.log'
        log.rename(kept)
        log.symlink_to(kept)
        with mock.patch('sys.stderr'):
            self.assertEqual(sup._gate_start_refusal(self.TID, str(log)),
                             'the pipeline log could not be read')

    def test_a_policy_approval_in_semi_auto_queues_nothing(self):
        self._seed('semi-auto', 'policy')
        self._assert_no_start(self._release(), 'policy')

    def test_a_policy_approval_in_a_log_tightened_later_queues_nothing(self):
        self._seed('auto', 'policy')
        with open(self.state / f'{self.TID}-pipeline.log', 'a') as fh:
            fh.write('2026-09-23T00:09:00Z|META|autonomy|info|manual\n')
        self._assert_no_start(self._release(), 'policy')

    def test_no_mode_in_the_log_queues_nothing_for_a_policy_approval(self):
        self._seed('auto', 'policy')
        log = self.state / f'{self.TID}-pipeline.log'
        log.write_text(log.read_text().replace(
            '|META|autonomy|info|auto\n', '|META|other|info|x\n'))
        self._assert_no_start(self._release(), 'policy')

    def test_no_manifest_queues_nothing(self):
        self._seed('auto', 'policy', manifest=False)
        self._assert_no_start(self._release(), 'approval')

    def test_a_manifest_that_is_not_json_queues_nothing(self):
        self._seed('semi-auto', 'human')
        self.manifest.write_text('{not json')
        self._assert_no_start(self._release(), 'approval')

    def test_an_approval_that_is_not_recorded_queues_nothing(self):
        self._seed('semi-auto', 'human', approved=False)
        self._assert_no_start(self._release(), 'approval')

    def test_another_provenance_queues_nothing(self):
        self._seed('auto', 'agent')
        self._assert_no_start(self._release(), 'approval')

    def test_an_open_question_to_a_person_queues_nothing(self):
        # Both holds open: the release of the gate hold must not leave a
        # start behind that the later answer in a comment would set off.
        self._seed('semi-auto', 'human', question=True)
        self._assert_no_start(self._release(), 'question')

    def test_a_ticket_fleetd_never_started_queues_nothing(self):
        self._seed('semi-auto', 'human', started=False)
        self._assert_no_start(self._release(), 'never started')

    def test_a_worker_row_of_the_store_counts_as_started(self):
        self._seed('semi-auto', 'human', started=False)
        from fleetd import store
        with store.open_store(self.state) as st:
            st.record_worker_spawn(self.TID, 4242, generation=1)
        self.assertEqual(len(self._release()), 1)
