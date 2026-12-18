"""A managed fleetd takes a spawn-queue entry once (bug round B2).

A person's click rewrites the ticket's queue entry under the queue's
sidecar lock (the dashboard's `claim_queued`). When that happens while
fleetd starts the ticket from the entry it read, the rewritten entry must go
with the start, or a later pass takes it again and starts a second run. The
removal waits for the writers' lock at most `QUEUE_LOCK_WAIT_SECS`; a ticket
whose entry could not be removed in time is not taken again, is named on
`GET /health` (`QUEUE_ENTRY_NOT_REMOVED`), and is remembered over a restart
(the spawn-hold file). A click made after the start is a new click and
stays. An entry that is not a rewrite of the one started from (another
reason) stays, as `test_enforce_start.py` holds.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked, no model runs, nothing leaves the machine.
"""

import fcntl
import json
import sys
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import spawn_hold  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

TID = m.TID


def stamp(offset=0):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(
        time.time() + offset))


def rewrite_under_lock(queue_file, tid, timestamp):
    """What the dashboard's `claim_queued` does: under `{queue}.lock`, the
    ticket's entry becomes a newer person's click, written whole and
    renamed over the queue."""
    with open(str(queue_file) + '.lock', 'a+') as lf:
        fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
        try:
            out = []
            for line in queue_file.read_text().splitlines():
                entry = json.loads(line)
                if entry.get('tid') == tid:
                    entry.update(by='person', timestamp=timestamp,
                                 wait_for_blockers=False)
                out.append(json.dumps(entry))
            tmp = queue_file.with_name('.' + queue_file.name + '.tmp')
            tmp.write_text('\n'.join(out) + '\n')
            tmp.replace(queue_file)
        finally:
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)


class _LockHolder:
    """Holds the writers' lock (`{queue}.lock`) in another thread from
    `take()` until `release()`."""

    def __init__(self, qfile):
        self.qfile = qfile
        self.held, self.free = threading.Event(), threading.Event()
        self.thread = threading.Thread(target=self._hold)

    def _hold(self):
        with open(str(self.qfile) + '.lock', 'a+') as lf:
            fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
            self.held.set()
            self.free.wait(15)
            fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

    def take(self):
        self.thread.start()
        self.held.wait(5)

    def release(self):
        self.free.set()
        self.thread.join(5)


class TakenOnce(unittest.TestCase):

    def setUp(self):
        h = m.ManagedHarness()
        h.__enter__()
        self.addCleanup(h.__exit__, None, None, None)
        self.h = h
        self.qfile = sup_mod._queue_file_path(h.state_dir)
        h.prefetch(TID)
        self.qfile.write_text(json.dumps(
            {'tid': TID, 'reason': 'dispatched', 'by': 'person',
             'timestamp': stamp(5)}) + '\n')
        self.starts = []
        self.persist()
        # The start's wall-clock time: after the click of the entry.
        patch = mock.patch.object(sup_mod, '_queue_now', lambda: stamp(60),
                                  create=True)
        patch.start()
        self.addCleanup(patch.stop)
        wait = mock.patch.object(sup_mod, 'QUEUE_LOCK_WAIT_SECS', 0.2,
                                 create=True)
        wait.start()
        self.addCleanup(wait.stop)

    def persist(self):
        """As with the spawner: the spawn-hold file in the control
        directory, read back at a start."""
        h = self.h
        h.sup._spawn_holds = spawn_hold.SpawnHolds(
            control_state.path('spawn-hold', str(h.state_dir)), True,
            now=lambda: h.clock[0])

    def restart(self):
        h = self.h
        h.rec.stop()
        h._clear_dir()
        h.sup = sup_mod.Supervisor(
            state_dir=str(h.state_dir), pidfile=str(h.state_dir / 'test.pid'),
            spawn_enabled=True, max_concurrent=3, claude_bin='claude')
        h.rec = h.sup.control_facts_start(threaded=False)
        self.persist()
        h.prefetch(TID)     # the new process's first directive fetch

    def pass_(self, n=1):
        for _ in range(n):
            self.h.clock[0] += 1000
            with self.h.sup._state_lock:
                self.h.sup._consume_queue_locked()

    def dispatch_with(self, during=lambda: None):
        """The ticket's start, with `during` run while it starts (between
        fleetd's read of the queue and its removal of the entry)."""
        def start(tid, reason):
            self.starts.append(tid)
            during()
            return True
        return mock.patch.object(self.h.sup, '_dispatch_phase_locked', start)

    def click(self, offset):
        """A concurrent writer: a person's click rewrites the entry."""
        writer = threading.Thread(target=rewrite_under_lock, args=(
            self.qfile, TID, stamp(offset)))
        writer.start()
        writer.join(5)

    def queued(self):
        return [e.get('timestamp') for e in
                sup_mod._read_queue_entries(self.h.state_dir)]

    def codes(self):
        return [(r['tid'], r['code'])
                for r in self.h.sup._health_state.get('spawn_held') or ()]

    def test_a_click_while_it_starts_is_that_start(self):
        """A concurrent writer rewrites the entry during the start: the
        entry is gone after the pass, and no later pass starts the ticket
        again."""
        with self.dispatch_with(lambda: self.click(30)):
            self.pass_()
            self.assertEqual(self.queued(), [])
            self.pass_(3)
        self.assertEqual(self.starts, [TID])

    def test_a_lock_held_too_long_is_shown_and_retried_first(self):
        """The writers' lock is held past the bounded wait: the pass ends
        in time, the entry stays, `GET /health` names it, and the next pass
        removes it first, also when no worker may start (all slots used)."""
        lock = _LockHolder(self.qfile)
        self.addCleanup(lock.release)
        with self.dispatch_with(lock.take):
            begun = time.monotonic()
            self.pass_()
            self.assertLess(time.monotonic() - begun, 5)
            self.assertEqual(len(self.queued()), 1)
            self.assertEqual(self.codes(),
                             [(TID, 'QUEUE_ENTRY_NOT_REMOVED')])
            self.pass_()                      # still locked: not taken
            self.h.sup._max_concurrent = 0    # the slot is the worker's
            lock.release()
            self.pass_()
            self.assertEqual(self.queued(), [])
            self.assertEqual(self.codes(), [])
            self.h.sup._max_concurrent = 3
            self.pass_(2)
        self.assertEqual(self.starts, [TID])

    def stopped_before_the_removal(self):
        """Started, the entry not removed (lock held), fleetd killed."""
        lock = _LockHolder(self.qfile)
        self.addCleanup(lock.release)
        with self.dispatch_with(lock.take):
            self.pass_()
        lock.release()
        self.assertEqual(len(self.queued()), 1)

    def test_a_restart_removes_a_click_made_during_the_start(self):
        self.stopped_before_the_removal()
        self.click(30)                       # before the start's time
        self.restart()
        with self.dispatch_with():
            self.pass_(3)
        self.assertEqual((self.starts, self.queued()), ([TID], []))

    def test_a_click_after_the_start_is_not_folded_into_it(self):
        """A person's new click while the old entry stays is that person's
        click: judged as one, never removed as the old start."""
        self.stopped_before_the_removal()
        self.click(90)                       # after the start's time
        self.restart()
        with self.dispatch_with():
            self.pass_(2)
        # Judged as a person's click: it starts the run again.
        self.assertEqual((self.starts, self.queued()), ([TID, TID], []))

    def test_a_dropped_entry_a_click_replaced_stays(self):
        """Unchanged (a guard that holds on the old code too): an entry
        fleetd drops goes by entry, so a click that replaced it meanwhile
        stays."""
        entry = {'tid': TID, 'reason': 'dispatched'}
        self.qfile.write_text(json.dumps(entry) + '\n')
        rewrite_under_lock(self.qfile, TID, stamp(30))
        sup_mod._remove_consumed_entries(self.h.state_dir, (), [entry])
        self.assertEqual(
            [e['tid'] for e in sup_mod._read_queue_entries(self.h.state_dir)],
            [TID])


if __name__ == '__main__':
    unittest.main()
