"""A managed fleetd takes a spawn-queue entry once (bug round B2).

A person's click rewrites the ticket's queue entry under the queue's
sidecar lock (the dashboard's `claim_queued`). When that happens while
fleetd starts the ticket from the entry it read, the rewritten entry must go
with the start, or a later pass takes it again and starts a second run. The
removal waits for the writers' lock at most `QUEUE_LOCK_WAIT_SECS`; a ticket
whose entry could not be removed in time is not taken again. An entry that
is not a rewrite of the one started from (another reason) stays, as
`test_enforce_start.py` holds.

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

    def pass_(self):
        with self.h.sup._state_lock:
            self.h.sup._consume_queue_locked()

    def dispatch_with(self, during):
        """The ticket's start, with `during` run while it starts (between
        fleetd's read of the queue and its removal of the entry)."""
        def start(tid, reason):
            self.starts.append(tid)
            during()
            return True
        return mock.patch.object(self.h.sup, '_dispatch_phase_locked', start)

    def test_a_click_while_it_starts_is_that_start(self):
        """A concurrent writer rewrites the entry during the start: the
        entry is gone after the pass, and no later pass starts the ticket
        again."""
        def click():
            writer = threading.Thread(target=rewrite_under_lock, args=(
                self.qfile, TID, stamp(30)))
            writer.start()
            writer.join(5)
        with self.dispatch_with(click):
            self.pass_()
            self.assertFalse(self.qfile.exists())
            for _ in range(3):
                self.h.clock[0] += 1000
                self.pass_()
        self.assertEqual(self.starts, [TID])

    def test_a_lock_held_too_long_leaves_the_entry_but_takes_it_once(self):
        """The writers' lock is held past the bounded wait: the entry stays
        for now, the ticket is not started again, and the next pass that
        gets the lock removes it."""
        held, release = threading.Event(), threading.Event()

        def hold_lock():
            with open(str(self.qfile) + '.lock', 'a+') as lf:
                fcntl.flock(lf.fileno(), fcntl.LOCK_EX)
                held.set()
                release.wait(10)
                fcntl.flock(lf.fileno(), fcntl.LOCK_UN)

        holder = threading.Thread(target=hold_lock)

        def take_the_lock():
            holder.start()
            held.wait(5)
        with mock.patch.object(sup_mod, 'QUEUE_LOCK_WAIT_SECS', 0.2), \
                self.dispatch_with(take_the_lock):
            begun = time.monotonic()
            self.pass_()
            self.assertLess(time.monotonic() - begun, 5)
            self.assertTrue(self.qfile.exists())
            self.assertEqual(set(self.h.sup._queue_taken), {TID})
            self.h.clock[0] += 1000
            self.pass_()                      # still locked: not taken
            release.set()
            holder.join(5)
            self.h.clock[0] += 1000
            self.pass_()                      # removed now
            self.assertFalse(self.qfile.exists())
            self.assertEqual(self.h.sup._queue_taken, {})
            self.h.clock[0] += 1000
            self.pass_()
        self.assertEqual(self.starts, [TID])

    def test_a_dropped_entry_a_click_replaced_stays(self):
        """Unchanged: an entry fleetd drops goes by entry, so a click that
        replaced it meanwhile stays."""
        entry = {'tid': TID, 'reason': 'dispatched'}
        self.qfile.write_text(json.dumps(entry) + '\n')
        rewrite_under_lock(self.qfile, TID, stamp(30))
        sup_mod._remove_consumed_entries(self.h.state_dir, (), [entry],
                                         wait=1)
        self.assertEqual(
            [e['tid'] for e in sup_mod._read_queue_entries(self.h.state_dir)],
            [TID])


if __name__ == '__main__':
    unittest.main()
