"""The cap on tickets worked at once changes while fleetd runs
(plugin-repo-split, `fleetd-runtime-cap`; ticket_cap.py).

Drives the real queue pass through the cycle-trace harness. No worker is
forked, no model runs, nothing leaves the machine. The parity class asks
`fleet_ticket_cap` (lib/fleet-config.sh) about the same files.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))

from fleetd import control_state  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import ticket_cap  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402

CONFIG = HERE.parent.parent / 'lib' / 'fleet-config.sh'
NAME, LAST = 'fleetd-ticket-cap', 'fleetd-ticket-cap.last'


def put(folder, text, name=NAME):
    """As Dexter writes it: a rename in the same folder."""
    new = Path(folder) / f'{name}.new'
    new.write_bytes(text if isinstance(text, bytes) else text.encode())
    os.rename(new, Path(folder) / name)


class QueuePass(unittest.TestCase):

    def setUp(self):
        self.h = ct.Harness('simple')
        self.h.__enter__()
        self.addCleanup(self.h.__exit__, None, None, None)
        self.sup = self.h.sup
        self.sup._max_concurrent = 3
        self.dir = self.h.state_dir
        self.live = 0
        self.ended = []

    def queue(self, *tids):
        with open(sup_mod._queue_file_path(self.dir), 'a') as queue:
            for tid in tids:
                queue.write(json.dumps(
                    {'tid': tid, 'reason': 'test', 'generation': 1}) + '\n')

    def run_pass(self):
        """The tickets one queue pass starts, with `self.live` workers."""
        rows = [{'tid': f'L-{i}'} for i in range(self.live)]
        children = mock.MagicMock()
        children.__iter__.side_effect = lambda: iter(rows)
        children.get.side_effect = lambda tid: None
        children.list_workers.return_value = rows
        self.children = children
        started = []
        with mock.patch.object(self.sup, '_children', children), \
                mock.patch.object(
                    self.sup, '_dispatch_phase_locked',
                    lambda tid, reason: started.append(tid) or True), \
                self.sup._state_lock:
            self.sup._consume_queue_locked()
        self.live += len(started)
        return started

    def test_no_file_is_the_start_value(self):
        self.queue('T-1', 'T-2', 'T-3', 'T-4')
        self.assertEqual(len(self.run_pass()), 3)
        self.assertEqual(sorted(p.name for p in Path(self.dir).glob(
            NAME + '*')), [])

    def test_lowered_below_the_live_count(self):
        self.live = 4
        put(self.dir, '2\n')
        self.queue('T-1', 'T-2')
        for live in (4, 3, 2):
            self.live = live
            self.assertEqual(self.run_pass(), [], live)
            # No worker was ended or taken out of the table.
            touched = {c[0] for c in self.children.method_calls}
            self.assertLessEqual(touched, {'get', 'list_workers'})
        self.live = 1
        self.assertEqual(self.run_pass(), ['T-1'])
        self.assertEqual(self.run_pass(), [])

    def test_raised_without_a_restart(self):
        put(self.dir, '2')
        self.queue('T-1', 'T-2', 'T-3', 'T-4', 'T-5')
        self.assertEqual(len(self.run_pass()), 2)
        put(self.dir, '4')
        self.assertEqual(len(self.run_pass()), 2)
        self.assertEqual(self.live, 4)

    def test_above_the_start_value(self):
        put(self.dir, '5')
        self.queue(*(f'T-{i}' for i in range(7)))
        self.assertEqual(len(self.run_pass()), 5)

    def test_health_tells_the_cap_in_use(self):
        self.sup._sync_health()
        self.assertEqual(self.sup._health_state['max_concurrent'], 3)
        put(self.dir, '1')
        self.sup._sync_health()
        self.assertEqual(self.sup._health_state['max_concurrent'], 1)
        self.assertIn('ticket-cap', sup_mod.CAPABILITIES)


class Reading(unittest.TestCase):

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.dir = Path(temp.name)
        self.said = []

    def cap(self):
        return ticket_cap.TicketCap(self.dir, self.said.append)

    def test_a_bad_or_missing_file_keeps_the_last_good_value(self):
        def link():
            (self.dir / 'other').write_text('9')
            (self.dir / NAME).unlink()
            (self.dir / NAME).symlink_to('other')
        for what, damage in {
                'words': lambda: put(self.dir, 'many'),
                'empty': lambda: put(self.dir, ''),
                'zero': lambda: put(self.dir, '0'),
                'too high': lambda: put(self.dir, '100'),
                'missing': lambda: (self.dir / NAME).unlink(),
                'link': link}.items():
            with self.subTest(what=what):
                (self.dir / NAME).unlink(missing_ok=True)
                put(self.dir, '7')
                cap = self.cap()
                self.assertEqual(cap.now(3), 7)
                damage()
                self.said.clear()
                self.assertEqual([cap.now(3) for _ in range(3)], [7, 7, 7])
                self.assertEqual(len(self.said), 1, self.said)
                # A restarted fleetd holds to it too, and says so once.
                self.said.clear()
                again = self.cap()
                self.assertEqual([again.now(3), again.now(3)], [7, 7])
                self.assertEqual(len(self.said), 1, self.said)

    def test_a_good_value_after_a_bad_one_is_used_and_a_new_fault_is_told(
            self):
        put(self.dir, '7')
        cap = self.cap()
        cap.now(3)
        put(self.dir, 'x')
        cap.now(3)
        put(self.dir, '5')
        self.assertEqual(cap.now(3), 5)
        self.said.clear()
        put(self.dir, 'x')
        self.assertEqual(cap.now(3), 5)
        self.assertEqual(len(self.said), 1, self.said)

    def test_a_file_that_was_never_good_leaves_the_start_value(self):
        put(self.dir, 'x')
        cap = self.cap()
        self.assertEqual([cap.now(3), cap.now(3)], [3, 3])
        self.assertEqual(len(self.said), 1, self.said)
        self.assertFalse((self.dir / LAST).exists())

    def test_the_last_value_is_read_at_use_not_when_built(self):
        cap = self.cap()
        put(self.dir, '7', LAST)
        self.assertEqual(cap.now(3), 7)

    def test_an_unusable_control_setting_never_raises(self):
        with mock.patch.dict(os.environ, {
                'FLEET_CONTROL_STATE_DIR': 'relative/dir'}):
            self.assertEqual(self.cap().now(3), 3)

    def test_the_last_value_that_cannot_be_written_is_kept_in_memory(self):
        put(self.dir, '7')
        cap = self.cap()
        with mock.patch.object(ticket_cap.worker_file, 'write_atomic_path',
                               side_effect=OSError('full')):
            self.assertEqual(cap.now(3), 7)
        (self.dir / NAME).unlink()
        self.assertEqual(cap.now(3), 7)

    def test_the_control_directory_when_it_is_set(self):
        split = self.dir / 'control'
        split.mkdir()
        put(split, '6')
        put(self.dir, '9')
        with mock.patch.dict(os.environ, {
                'FLEET_CONTROL_STATE_DIR': str(split),
                'FLEET_WORKER_EXCHANGE_DIR': str(self.dir / 'exchange')}):
            self.assertEqual(control_state.path(
                'ticket-cap', str(self.dir)), split / NAME)
            self.assertEqual(self.cap().now(3), 6)
            self.assertTrue((split / LAST).exists())


class Parity(unittest.TestCase):
    """fleetd and the fleet scripts give the same answer."""

    TEXTS = [None, '1', '2\n', '99', '7\n\n', '0', '00', '07', '100', '-1',
             '+2', '2.0', ' 2', '2 ', '2\r\n', '2\n3', '', '\n', 'x',
             '2\0', '\n2', '1' * 40, '2' + '\n' * 40]

    def bash(self, folder, env):
        clean = {k: v for k, v in os.environ.items()
                 if not k.startswith('FLEET')}
        got = subprocess.run(
            ['bash', '-c', 'source "$1" >/dev/null 2>&1; '
             'fleet_ticket_cap "$2"', '_', str(CONFIG), str(folder)],
            env={**clean, **env}, capture_output=True, text=True, timeout=60)
        self.assertEqual((got.returncode, got.stderr), (0, ''))
        return int(got.stdout)

    def test_same_answer(self):
        for text in self.TEXTS:
            for last in (None, '8\n', 'x'):
                with self.subTest(text=text, last=last), \
                        tempfile.TemporaryDirectory() as folder:
                    if text is not None:
                        put(folder, text)
                    if last is not None:
                        put(folder, last, LAST)
                    # The script first: fleetd's read may keep a new value.
                    script = self.bash(folder, {'FLEET_MAX_CONCURRENT': '4'})
                    fleetd = ticket_cap.TicketCap(
                        folder, lambda _text: None).now(4)
                    self.assertEqual(script, fleetd)

    def test_the_control_directory_when_it_is_set(self):
        with tempfile.TemporaryDirectory() as folder:
            split = Path(folder) / 'control'
            split.mkdir()
            put(split, '6')
            put(folder, '9')
            self.assertEqual(self.bash(folder, {
                'FLEET_CONTROL_STATE_DIR': str(split)}), 6)


if __name__ == '__main__':
    unittest.main()
