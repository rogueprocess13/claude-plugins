"""The LOG_UNREADABLE hold: work a cleared hold put off that keeps failing.

Run: python3 -m pytest fleet-controller/fleetd/tests/test_log_hold_replay.py -v

After `log_hold.REDRIVE_TRIES` failed tries the job is not dropped: one
notice goes out, the ticket is listed as `replay-failed` in the health
state and the state file, and the job is tried again every
`log_hold.REPLAY_RETRY_SECS` seconds until a try succeeds. A restart still
finds the stored job.
"""
import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import log_hold  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import test_log_hold_review2 as review2  # noqa: E402
from fleetd.tests import test_log_reads as base  # noqa: E402

TID = base.TID


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Replay(review2._Fleet):

    def setUp(self):
        super().setUp()
        self.clock = 1000.0
        self.sup._log_hold_clock = lambda: self.clock

    def raising(self, times):
        real = self.sup._replay_held_reap_locked
        calls = []

        def replay(*a, **k):
            calls.append(a[0])
            if len(calls) <= times:
                raise RuntimeError('boom /secret/path')
            return real(*a, **k)
        return calls, mock.patch.object(
            self.sup, '_replay_held_reap_locked', replay)

    def give_up(self, patch):
        self.run_then_plant('fifo')
        self.fix()
        with patch:
            for _ in range(log_hold.REDRIVE_TRIES):
                self.cycle()

    def listed(self):
        return [(row['tid'], row['reason'], row['file'])
                for row in self.sup._health_state['log_unreadable']]

    def state_file(self):
        return json.loads((self.state / log_hold.STATE_FILE).read_text())


class AJobThatFailedThreeTimes(_Replay):

    def test_one_notice_and_the_ticket_stays_listed(self):
        calls, patch = self.raising(99)
        self.give_up(patch)
        self.assertEqual(len(calls), log_hold.REDRIVE_TRIES)
        replay = [n for n in self.notices if 'put off failed' in n[1]]
        self.assertEqual(len(replay), 1)
        thread, text = replay[0]
        self.assertEqual(thread, TID)
        self.assertEqual(text, log_hold.replay_notice_text(
            TID, 'RuntimeError'))
        self.assertNotIn('secret', text)
        self.assertNotIn('/', text)
        self.assertEqual(self.listed(), [(TID, 'replay-failed', '')])
        self.assertEqual(self.state_file()['replay_failed'], [TID])
        # Not a `held` row: its readers tell a person to put a file back.
        self.assertEqual(self.state_file()['held'], [])
        self.assertIn(TID, self.sup._log_hold_redrive)
        self.assertTrue(self.deferred_file().is_file())
        self.assertEqual(self.reconciled, [])
        self.assertIn('given up for now (replay-failed)',
                      self.out.getvalue())
        self.assertNotIn('secret', self.out.getvalue())

    def test_no_try_and_no_notice_before_the_interval(self):
        calls, patch = self.raising(99)
        self.give_up(patch)
        self.clock += log_hold.REPLAY_RETRY_SECS - 1
        with patch:
            for _ in range(5):
                self.cycle()
        self.assertEqual(len(calls), log_hold.REDRIVE_TRIES)
        self.assertEqual(
            len([n for n in self.notices if 'put off failed' in n[1]]), 1)
        self.assertEqual(self.listed(), [(TID, 'replay-failed', '')])

    def test_one_try_per_interval_and_still_one_notice(self):
        calls, patch = self.raising(99)
        self.give_up(patch)
        with patch:
            for step in (1, 2, 3):
                self.clock += log_hold.REPLAY_RETRY_SECS
                self.cycle()
                self.cycle()
                self.assertEqual(len(calls), log_hold.REDRIVE_TRIES + step)
        self.assertEqual(
            len([n for n in self.notices if 'put off failed' in n[1]]), 1)
        self.assertEqual(self.listed(), [(TID, 'replay-failed', '')])
        self.assertEqual(self.reconciled, [])

    def test_a_later_try_that_works_reconciles_once_and_clears(self):
        calls, patch = self.raising(log_hold.REDRIVE_TRIES)
        self.give_up(patch)
        self.assertEqual(self.reconciled, [])
        self.clock += log_hold.REPLAY_RETRY_SECS
        with patch:
            self.cycle()
            self.assertEqual(self.reconciled, [[TID]])
            self.assertEqual(self.listed(), [])
            self.assertEqual(self.sup._log_hold_redrive, {})
            self.assertEqual(self.sup._log_hold_retry_at, {})
            self.assertFalse(self.deferred_file().exists())
            self.assertNotIn('replay_failed', self.state_file())
            self.clock += 10 * log_hold.REPLAY_RETRY_SECS
            for _ in range(3):
                self.cycle()
        self.assertEqual(len(calls), log_hold.REDRIVE_TRIES + 1)
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.events, [(TID, 'non-terminal-exit')])
        self.assertIn('replay-failed cleared', self.out.getvalue())

    def test_a_restart_finds_the_job_and_reconciles(self):
        calls, patch = self.raising(99)
        self.give_up(patch)
        self.restart()
        self.assertIn(TID, self.sup._log_hold_redrive)
        self.assertEqual(self.sup._log_hold_retry_at, {})
        self.cycle()
        self.assertEqual(self.reconciled, [[TID]])
        self.assertEqual(self.sup._log_hold_redrive, {})

    def test_a_full_list_gives_the_job_up_as_before(self):
        with self.sup._state_lock:
            for n in range(log_hold.REPLAY_FAILED_MAX):
                self.sup._log_hold_retry_at[f'FULL-{n}'] = 10 ** 12
        calls, patch = self.raising(99)
        self.give_up(patch)
        self.assertNotIn(TID, self.sup._log_hold_retry_at)
        self.assertNotIn(TID, self.sup._log_hold_redrive)
        self.assertEqual(len(self.sup._log_hold_retry_at),
                         log_hold.REPLAY_FAILED_MAX)
        self.assertEqual(
            [n for n in self.notices if 'put off failed' in n[1]], [])
        self.assertIn('given up; a fleetd restart', self.out.getvalue())
        with patch:
            self.clock += log_hold.REPLAY_RETRY_SECS
            self.cycle()
        self.assertEqual(len(calls), log_hold.REDRIVE_TRIES)


class TheList(unittest.TestCase):

    def _holds(self, tmp):
        return log_hold.LogHolds(tmp, lambda tid: [], lambda: tmp,
                                 now=lambda: 0.0)

    def test_it_is_bounded(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            holds = self._holds(tmp)
            for n in range(log_hold.REPLAY_FAILED_MAX):
                self.assertTrue(holds.replay_failed(f'T-{n}'))
            self.assertFalse(holds.replay_failed('T-more'))
            self.assertTrue(holds.replay_failed('T-0'))
            self.assertEqual(len(holds.replay_failed_tids()),
                             log_hold.REPLAY_FAILED_MAX)

    def test_no_file_for_a_deployment_that_never_had_one(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            holds = self._holds(tmp)
            self.assertTrue(holds.save())
            self.assertEqual(os.listdir(tmp), [])
            self.assertEqual(holds.health(), [])
            self.assertFalse(holds.replay_done('T-1'))


if __name__ == '__main__':
    unittest.main()
