"""Supervisor tests on a worker's life (adoption, kill, reap, exit) and on
what the HTTP handlers do with a request body.

`test_supervisor.py` is not to grow; tests of these paths go here. No test
starts fleetd, and no test signals a process it did not start itself.
"""
import json
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.supervisor import Supervisor  # noqa: E402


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


if __name__ == '__main__':
    unittest.main()
