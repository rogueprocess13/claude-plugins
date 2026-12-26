"""Who starts a run in a managed deployment (control-enforcement, slice E2b):
the start rule in the queue pass, the tickets it drops, the holds of another
ledger, the blockers, the limits of a new run, and a ledger set aside.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked, no model runs, nothing leaves the machine.
"""

import contextlib
import fcntl
import hashlib
import io
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import _unmanaged_start_trace  # noqa: E402
from fleetd import blockers  # noqa: E402
from fleetd import clear_holds  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import enforce  # noqa: E402
from fleetd import facts as facts_mod  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
from fleetd import post_dispatch  # noqa: E402
from fleetd import spawn_hold  # noqa: E402
from fleetd import store  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402

TID = m.TID


def stamp(offset=0):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(
        time.time() + offset))


class _Case(unittest.TestCase):
    def harness(self, *args, **kwargs):
        h = m.ManagedHarness(*args, **kwargs)
        h.__enter__()
        self.addCleanup(h.__exit__, None, None, None)
        self.told = []
        self.watch(h)
        return h

    def watch(self, h):
        h.sup._notify_control = (
            lambda tid, text: self.told.append((tid, text)) or True)
        # As with two users: in the split layout, so read back.
        h.sup._spawn_holds = spawn_hold.SpawnHolds(
            control_state.path('spawn-hold', str(h.state_dir)), True,
            now=lambda: h.clock[0])

    def put(self, h, *entries):
        with open(sup_mod._queue_file_path(h.state_dir), 'a') as queue:
            for entry in entries:
                h.prefetch(entry['tid'])
                queue.write(json.dumps(
                    {'reason': 'dispatched', **entry}) + '\n')

    def click(self, h, tid=TID, offset=5, **more):
        self.put(h, {'tid': tid, 'by': 'person', 'timestamp': stamp(offset),
                     **more})

    def queued(self, h):
        return [e['tid'] for e in sup_mod._read_queue_entries(h.state_dir)]

    def restart(self, h, ledger=True, store_too=False, files_too=False):
        """fleetd stops and starts again. `ledger=False`: the ledger was set
        aside in between."""
        h.rec.stop()
        h._clear_dir()
        state = str(h.state_dir)
        if not ledger:
            for path in (control_state.path('ledger', state),
                         control_state.path('facts', state)):
                shutil.rmtree(path, ignore_errors=True)
            control_state.path('ledger-pending', state).unlink(
                missing_ok=True)
            for path in Path(state).glob('control-ledger*'):
                path.unlink()
        if store_too:
            for path in store.store_path(h.state_dir).parent.glob(
                    store.store_path(h.state_dir).name + '*'):
                path.unlink()
        if files_too:
            for path in (*h.state_dir.glob('*generation*'),
                         *h.state_dir.glob('*-fence*'),
                         *h.state_dir.rglob('*run*.json')):
                if path.is_file():
                    path.unlink()
        h.sup = sup_mod.Supervisor(
            state_dir=state, pidfile=str(h.state_dir / 'test.pid'),
            spawn_enabled=True, max_concurrent=3, claude_bin='claude')
        h.rec = h.sup.control_facts_start(threaded=False)
        self.watch(h)
        h.drain()
        h.prefetch()

    def starts(self, h, tid=TID):
        return [r['ext'] for r in h.records()
                if r.get('topic') == 'ticket-start'
                and r['ext']['ticket'] == tid]

    def step(self, h, step, position=None):
        """A run that stands after `step`: its worker gone, no entry."""
        h.sup._children.remove(TID)
        sup_mod._store_record_position(str(h.state_dir), TID,
                                       position or step)

    def finish(self, h):
        """The run ends with fleetd's own `done`."""
        h.sup._children.remove(TID)
        h.rec.terminal(TID, h.sup._resolve_generation(TID) - 1, 'done')
        h.drain()
        self.assertTrue(h.rec.run_done(TID))


class StartRule(_Case):

    def test_a_click_is_recorded_and_starts_the_ticket(self):
        h = self.harness()
        self.click(h)
        h.passes()
        self.assertEqual([s['epoch'] for s in self.starts(h)], [1])
        self.assertEqual(h.position(), 'STEP_1')
        self.assertEqual(len(h.forks), 1)
        self.assertEqual(self.queued(h), [])

    def test_an_entry_of_nobody_starts_nothing(self):
        """Also one that says `by` in another way. The hold row goes too."""
        for by in ({}, {'by': 'fleetd'}, {'by': True}, {'by': ['person']}):
            h = self.harness()
            sup_mod._store_set_hold(str(h.state_dir), TID, 'human', 'h', 'r',
                                    1)
            self.put(h, {'tid': TID, 'timestamp': stamp(5), **by})
            h.passes(2)
            self.assertEqual((h.forks, self.starts(h), self.queued(h)),
                             ([], [], []))
            self.assertFalse(sup_mod._store_ticket_is_held(h.state_dir, TID))
            self.assertEqual(self.told, [(TID, spawn_hold.dropped_text(TID))])
            self.told.clear()

    def test_an_entry_goes_on_with_a_run_that_has_begun(self):
        """A restart writes such an entry: no new record."""
        h = self.harness()
        h.begin()
        self.put(h, {'tid': TID, 'reason': 'reconcile'})
        h.passes()
        self.assertEqual(len(h.forks), 1)
        self.assertEqual(len(self.starts(h)), 1)

    def test_fleetds_own_entries_after_done_are_kept(self):
        """A merge that waits and the rest of a reap finish the run that is
        over. Any other entry is gone, and no one is told."""
        for reason, stays in (('merge-waits', True), ('reap-resume', True),
                              ('reconcile', False)):
            h = self.harness()
            h.begin()
            h.observe()
            self.finish(h)
            self.put(h, {'tid': TID, 'reason': reason})
            tried = []
            with mock.patch.object(
                    h.sup, '_dispatch_phase_locked',
                    lambda tid, why: tried.append(why) or False):
                h.passes()
            self.assertEqual(tried, [reason] if stays else [])
            self.assertEqual(self.queued(h), [TID] if stays else [])
            self.assertEqual(self.told, [])
            self.assertEqual(h.sup._spawn_holds.dropped(), [])

    def test_one_click_is_one_start(self):
        """The same entry again after the run is over starts nothing; a new
        click begins run 2 at the entry gate at the latest."""
        h = self.harness()
        self.click(h)
        h.passes()
        used = self.starts(h)[0]['entry']
        self.step(h, 'STEP_5')
        self.finish(h)
        self.put(h, {'tid': TID, 'by': 'person', 'timestamp': used})
        h.passes()
        self.assertEqual((len(self.starts(h)), self.queued(h)), (1, []))
        self.assertEqual(h.rec.epoch_of(TID), 1)

        self.click(h, offset=60)
        seen = []
        real = h.rec.record_start

        def spy(*args):
            seen.append(h.position())       # stored before the record
            return real(*args)
        with mock.patch.object(h.rec, 'record_start', spy):
            h.passes()
        self.assertEqual(seen, [facts_mod.ADOPT_FLOOR])
        self.assertEqual([s['epoch'] for s in self.starts(h)], [1, 2])

    def test_a_click_on_a_run_that_goes_on_keeps_its_place(self):
        h = self.harness()
        self.click(h)
        h.passes()
        self.step(h, 'STEP_5')
        self.click(h, offset=60)
        with mock.patch.object(h.sup, '_dispatch_phase_locked',
                               lambda tid, reason: False):
            h.passes()
        self.assertEqual([s['epoch'] for s in self.starts(h)], [1, 1])
        self.assertEqual(h.position(), 'STEP_5')

    def test_three_failed_preambles_are_one_start(self):
        h = self.harness()
        self.click(h)
        with mock.patch.object(h.sup, '_dispatch_phase_locked',
                               lambda tid, reason: False):
            h.passes(3)
        self.assertEqual(len(self.starts(h)), 1)
        self.assertEqual(self.queued(h), [TID])
        h.passes()
        self.assertEqual((len(h.forks), len(self.starts(h))), (1, 1))

    def test_killed_between_the_fork_and_the_removal(self):
        """The entry is still there at the next start of fleetd."""
        h = self.harness()
        self.click(h)
        with mock.patch.object(sup_mod, '_remove_consumed_entries',
                               side_effect=KeyboardInterrupt), \
                self.assertRaises(KeyboardInterrupt):
            h.passes()
        self.assertEqual((len(h.forks), self.queued(h)), (1, [TID]))
        self.restart(h)
        h.passes()
        self.assertEqual(len(self.starts(h)), 1)

    def test_killed_between_the_place_and_the_record(self):
        h = self.harness()
        h.begin()
        h.observe()
        self.step(h, 'STEP_5')
        self.finish(h)
        self.click(h)
        with mock.patch.object(h.rec, 'record_start',
                               side_effect=KeyboardInterrupt), \
                self.assertRaises(KeyboardInterrupt):
            h.passes()
        self.restart(h)
        h.passes()
        self.assertEqual([s['epoch'] for s in self.starts(h)], [1, 2])
        self.assertNotIn('STEP_5', h.position())

    def test_the_record_is_not_written(self):
        """A busy or full ledger: nothing starts, the entry stays and a
        person can read why. A later pass starts it."""
        h = self.harness()
        self.click(h)
        for code in ('LEDGER_BUSY', 'LEDGER_WRITE_FAILED'):
            with mock.patch.object(h.rec, 'record_start',
                                   lambda *a, **k: code):
                h.passes()
            self.assertEqual((h.forks, self.queued(h)), ([], [TID]))
            self.assertEqual(h.waits(), 'SPAWN_NOT_RECORDED')
        h.passes()
        self.assertEqual((len(h.forks), self.queued(h)), (1, []))
        self.assertEqual(h.waits(), '')

    def test_the_place_is_not_stored(self):
        """Then the next run would begin past the gate: it does not begin."""
        h = self.harness()
        h.begin()
        h.observe()
        self.step(h, 'STEP_5')
        self.finish(h)
        self.click(h)
        with mock.patch.object(sup_mod, '_store_record_position',
                               lambda *a, **k: None):
            h.passes()
        self.assertEqual(len(self.starts(h)), 1)
        self.assertEqual(h.waits(), 'SPAWN_NOT_RECORDED')
        self.assertEqual(self.queued(h), [TID])

    def test_not_known_is_not_dropped(self):
        """The end of the last run could not be settled, or fleetd may not
        decide now: the entry waits."""
        h = self.harness()
        self.put(h, {'tid': TID})
        with mock.patch.object(h.rec, 'settle', lambda *a, **k: False):
            h.passes()
        self.assertEqual((self.queued(h), h.waits()),
                         ([TID], 'FACTS_PENDING'))
        h.sup._self_check = m.self_check(False)
        h.passes()
        self.assertEqual(self.queued(h), [TID])
        self.assertEqual(h.sup._spawn_holds.dropped(), [])

    def test_a_dropped_entry_is_that_entry(self):
        """A click written while the pass ran is not removed with it."""
        h = self.harness()
        old, new = ({'tid': TID, 'reason': 'x'},
                    {'tid': TID, 'reason': 'x', 'by': 'person'})
        queue = sup_mod._queue_file_path(h.state_dir)
        queue.write_text(json.dumps(new) + '\n' + json.dumps(old) + '\n')
        sup_mod._remove_consumed_entries(h.state_dir, set(), [old])
        self.assertEqual(list(sup_mod._read_queue_entries(h.state_dir)),
                         [new])

    def test_a_click_that_replaces_the_entry_being_started_stays(self):
        h = self.harness()
        h.begin()
        self.put(h, {'tid': TID, 'reason': 'reconcile'})
        real = h.sup._dispatch_phase_locked

        def replace(*args):
            sup_mod._queue_file_path(h.state_dir).unlink()
            self.click(h)
            return real(*args)
        with mock.patch.object(h.sup, '_dispatch_phase_locked', replace):
            h.passes()
        self.assertEqual((len(h.forks), self.queued(h)), (1, [TID]))

    def test_a_start_of_another_run_is_no_start(self):
        """The facts are in run 2 and the only start record is of run 1."""
        h = self.harness()
        h.begin()
        with h.rec._lock:
            h.rec.index._epoch(TID, 2)
        self.put(h, {'tid': TID, 'reason': 'merge-waits'})
        h.passes()
        self.assertEqual((h.forks, self.queued(h)), ([], []))
        self.assertEqual(len(self.told), 1)

    def test_a_new_run_forgets_the_old_steps_second_try(self):
        h = self.harness()
        h.begin()
        h.observe()
        self.finish(h)
        h.sup._spawn_retry[TID] = {'step_id': 'STEP_5', 'at': 0}
        self.click(h)
        seen = []
        with mock.patch.object(
                h.sup, '_dispatch_phase_locked',
                lambda *a: seen.append(dict(h.sup._spawn_retry)) or True):
            h.passes()
        self.assertEqual(seen, [{}])

    def test_a_click_ends_the_wait_for_a_person_at_once(self):
        h = self.harness()
        for _ in range(4):                       # the wait grows
            h.sup._spawn_holds.refused(TID, 'NO_START_RECORD')
        self.click(h)
        with h.sup._state_lock:
            h.sup._consume_queue_locked()
        self.assertEqual(len(h.forks), 1)
        self.assertEqual(h.waits(), '')

    def test_another_branch_is_still_told(self):
        """Managed, the start record begins the run, so the branch of the
        run before must come from there."""
        h = self.harness(seed=('META|branch-context|info|ticket=a;base=main;'
                               'integration=main',))
        h.begin()
        h.observe()
        h.rec.take_notices()
        self.finish(h)
        h.add('META|branch-context|info|ticket=b;base=main;integration=main')
        h.begin(2, stamp(5))
        h.observe()
        texts = [text for _tid, text in h.rec.take_notices()]
        self.assertEqual(len([t for t in texts
                              if 'runs again on another branch' in t]), 1)


class Dropped(_Case):

    def test_one_notice_over_restarts_until_the_next_start(self):
        h = self.harness()
        self.put(h, {'tid': TID})
        h.passes()
        self.put(h, {'tid': TID})
        h.passes()
        self.restart(h)
        self.put(h, {'tid': TID})
        h.passes()
        self.assertEqual(len(self.told), 1)
        self.assertEqual([r['code'] for r in h.sup._spawn_holds.dropped()],
                         ['NO_START_RECORD'])
        self.click(h)
        h.passes()
        self.assertEqual(h.sup._spawn_holds.dropped(), [])
        path = control_state.path('spawn-hold', str(h.state_dir))
        self.assertNotIn('dropped', json.loads(path.read_text()))

    def test_a_restart_before_the_mark_is_saved(self):
        """The hold pass comes after the pass that saves the marks, and the
        queue pass just before it."""
        for held in (True, False):
            h = self.harness()
            if held:
                sup_mod._store_set_hold(str(h.state_dir), TID, 'human', 'h',
                                        'r', 1)
                h.hold_pass()
                self.assertFalse(
                    sup_mod._store_ticket_is_held(h.state_dir, TID))
            else:
                self.put(h, {'tid': TID})
                with h.sup._state_lock:
                    h.sup._consume_queue_locked()
                self.assertEqual(self.queued(h), [])
            self.assertEqual(self.told, [])
            self.restart(h)
            h.passes(2)
            self.assertEqual([t for t, _ in self.told], [TID], held)
            self.assertEqual([r['tid'] for r in
                              h.sup._spawn_holds.dropped()], [TID])

    def test_a_mark_that_is_not_written_drops_nothing(self):
        """A full disk: the hold row and the entry stay for the next cycle."""
        h = self.harness()
        sup_mod._store_set_hold(str(h.state_dir), TID, 'human', 'h', 'r', 1)
        self.put(h, {'tid': 'T-2'})
        with mock.patch.object(spawn_hold.SpawnHolds, 'save',
                               lambda self: False):
            h.hold_pass()
            h.passes(2)
        self.assertTrue(sup_mod._store_ticket_is_held(h.state_dir, TID))
        self.assertEqual(self.queued(h), ['T-2'])
        h.hold_pass()
        h.passes()
        self.assertFalse(sup_mod._store_ticket_is_held(h.state_dir, TID))
        self.assertEqual(self.queued(h), [])
        self.assertEqual({t for t, _ in self.told}, {TID, 'T-2'})
        self.assertEqual(len(self.told), 2)

    def test_save_says_whether_it_is_written(self):
        with tempfile.TemporaryDirectory() as tmp:
            os.chmod(tmp, 0o700)
            holds = spawn_hold.SpawnHolds(Path(tmp) / 'h.json', True)
            self.assertTrue(holds.drop('T-1'))
            self.assertFalse(holds.drop('T-1'))          # nothing new
            with mock.patch.object(
                    spawn_hold.worker_file, 'write_atomic_path',
                    return_value=mock.Mock(ok=False)):
                self.assertFalse(holds.save())
            self.assertTrue(holds.save())
            self.assertTrue(holds.save())

    def test_a_full_disk_at_the_removal(self):
        """fleetd goes on, and the entry is gone at a later pass."""
        h = self.harness()
        self.put(h, {'tid': TID}, {'tid': 'T-2'})
        with mock.patch.object(sup_mod, '_remove_consumed_entries',
                               side_effect=OSError(28, 'no space')):
            h.passes()
        self.assertEqual(self.queued(h), [TID, 'T-2'])
        h.passes()
        self.assertEqual(self.queued(h), [])
        self.assertEqual(len(self.told), 2)

    def test_a_click_with_a_wrong_time_is_told(self):
        """In another form, or a clock was set back. Never a start, and
        never gone in silence; each such click is told once."""
        for over in (True, False):
            h = self.harness()
            self.click(h)
            h.passes()
            used = self.starts(h)[0]['entry']
            h.sup._children.remove(TID)
            if over:
                self.finish(h)
            else:
                sup_mod._store_set_hold(str(h.state_dir), TID, 'human', 'h',
                                        'r', 1)
            want = 0
            for wrong in (used.replace('Z', '.123456+00:00'), stamp(-300),
                          None, 7):
                del self.told[:]
                self.put(h, {'tid': TID, 'by': 'person', 'timestamp': wrong})
                h.passes(2)
                self.assertEqual(
                    self.told, [(TID, spawn_hold.dropped_text(
                        TID, 'START_NOT_ACCEPTED'))], (over, wrong))
                self.assertEqual(self.queued(h), [])
                want += 1
            self.assertEqual([r['code'] for r in
                              h.sup._spawn_holds.dropped()],
                             ['START_NOT_ACCEPTED'])
            self.assertEqual((len(self.starts(h)), len(h.forks)), (1, 1))
            # The hold of a run that goes on is not this entry's business.
            self.assertEqual(
                sup_mod._store_ticket_is_held(h.state_dir, TID), not over)
            # The used one again: nothing to tell.
            del self.told[:]
            if over:
                self.put(h, {'tid': TID, 'by': 'person', 'timestamp': used})
                h.passes()
                self.assertEqual((self.told, self.queued(h)), ([], []))

    def test_a_wrong_time_of_a_ticket_that_never_started(self):
        h = self.harness()
        self.put(h, {'tid': TID, 'by': 'person', 'timestamp': 'soon'})
        h.passes()
        self.assertEqual(self.told, [(TID, spawn_hold.dropped_text(
            TID, 'START_NOT_ACCEPTED'))])

    def test_no_second_click_is_removed_in_silence(self):
        """For each code a click can be dropped with, also when two clicks
        have the same time or none."""
        old = stamp(-9000)
        for entry, code in (
                ({'timestamp': old}, 'NO_START_RECORD'),
                ({'timestamp': None}, 'START_NOT_ACCEPTED'),
                ({}, 'START_NOT_ACCEPTED')):
            h = self.harness()
            del self.told[:]
            for n in (1, 2, 3):
                self.put(h, {'tid': TID, 'by': 'person', **entry})
                h.passes(2)
                self.assertEqual(self.queued(h), [])
                self.assertEqual(self.told, n * [
                    (TID, spawn_hold.dropped_text(TID, code))])

    def test_a_click_in_the_run_that_ended_since(self):
        """It was for that run: not a second one after it."""
        h = self.harness()
        self.click(h)
        h.passes()
        h.rec._clock = lambda: time.time() + 100
        self.finish(h)
        self.click(h, offset=50)
        h.passes()
        self.assertEqual((len(self.starts(h)), self.queued(h)), (1, []))
        self.assertIn('end of its last run', self.told[0][1])
        self.click(h, offset=120)
        h.passes()
        self.assertEqual(len(self.starts(h)), 2)
        self.finish(h)
        self.restart(h)                      # the time comes from the ledger
        self.assertTrue(enforce.timestamp_ok(h.rec.done_at(TID)))

    def test_the_open_merge_of_another_ledger_is_closed(self):
        """Or a person would read "start it again" and, each day, "fleetd
        goes on by itself"."""
        h = self.harness()
        h.begin()
        state = str(h.state_dir)
        for held in (False, True):
            post_dispatch._write(state, TID, {
                'tid': TID, 'step': 'STEP_5', 'generation': 1,
                'opened_at': stamp(), 'merge_waits': stamp(-3 * 86400),
                'items': [{'kind': 'auto_merge', 'name': 'merge',
                           'status': 'pending'}]})
            self.assertEqual(len(post_dispatch.waiting_merges(state)), 1)
            if held:
                sup_mod._store_set_hold(state, TID, 'human', 'h', 'r', 1)
            else:
                self.put(h, {'tid': TID, 'reason': 'merge-waits'})
            self.restart(h, ledger=False)
            h.hold_pass()
            h.passes()
            self.assertEqual(post_dispatch.waiting_merges(state), [])
        self.assertEqual(len(self.told), 1)

    def test_at_most_200_and_the_untold_stay(self):
        holds = spawn_hold.SpawnHolds(None, False, now=lambda: 1000)
        for n in range(200):
            holds.drop(f'T-{n}')
        holds.dropped_told('T-7')
        holds.drop('T-200')
        tids = [row['tid'] for row in holds.dropped()]
        self.assertEqual(len(tids), 200)
        self.assertNotIn('T-7', tids)
        holds.drop('T-201')
        self.assertNotIn('T-0', [r['tid'] for r in holds.dropped()])
        self.assertEqual(len(holds.dropped_notices()),
                         spawn_hold.NOTICES_PER_CYCLE)

    def test_a_damaged_file_is_an_empty_list(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'hold.json'
            for bad in ('x', [{'tid': 'T-1'}], [{'tid': '../x', 'at': 1}],
                        [{'tid': 'T-1', 'at': 'x'}]):
                path.write_text(json.dumps({'held': [], 'dropped': bad}))
                os.chmod(path, 0o600)
                holds = spawn_hold.SpawnHolds(path, True, now=lambda: 1000)
                self.assertEqual(holds.dropped(), [], bad)

    def test_health(self):
        h = self.harness()
        self.put(h, {'tid': TID})
        h.passes()
        got = self.health(h)
        self.assertEqual([(r['tid'], r['code']) for r in got['dropped']],
                         [(TID, 'NO_START_RECORD')])
        self.assertEqual((got['blocked'], got['spawn_held']), ([], []))

    def health(self, h):
        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        sent = []
        handler._send_json = lambda code, body: sent.append(body)
        handler.supervisor = h.sup
        handler.supervisor_state = h.sup._health_state
        handler.server = None
        handler._handle_health()
        return sent[0]


class Blockers(_Case):

    def harness(self, blocked_by=None, **kwargs):
        h = super().harness(**kwargs)
        self.manifests = {tid: {'blocked_by': on} for tid, on
                          in (blocked_by or {}).items()}
        self.words, self.asked = {}, []
        self.merged = []

        def word(tid, timeout):
            self.asked.append(tid)
            return self.words.get(tid, ('', False))
        self.now = [1000.0]
        h.sup._blockers = blockers.Blockers(
            self.manifests.get, word, lambda: self.now[0])
        h.sup._merge_poll_observations = lambda: self.merged
        return h

    def run_pass(self, h):
        """One queue pass with the dispatch itself left out."""
        started = []
        self.now[0] += 1000
        with mock.patch.object(h.sup, '_dispatch_phase_locked',
                               lambda tid, reason: started.append(tid)
                               or True):
            h.passes()
        return started

    def over(self, h, tid, pr=None):
        h.rec.terminal(tid, 5, 'done')
        if pr:
            with h.rec._lock:
                facts = h.rec.index.ticket(tid)
                facts.prs_seen.append(pr)
                facts.prs_verified.append(pr)
        h.drain()

    def test_a_chain_of_three_after_one_click(self):
        h = self.harness({'T-1': [], 'T-2': ['T-1'], 'T-3': ['T-2']})
        for tid in ('T-3', 'T-2', 'T-1'):
            self.click(h, tid, wait_for_blockers=True)
        self.assertEqual(self.run_pass(h), ['T-1'])
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(h.sup._health_state['blocked'], [
            {'tid': 'T-2', 'blockers': [{'tid': 'T-1', 'code': 'NOT_DONE'}]},
            {'tid': 'T-3', 'blockers': [
                {'tid': 'T-2', 'code': 'NOT_DONE'}]}])
        self.assertEqual(self.asked, [])     # T-2 is in the queue
        self.assertEqual(self.starts(h, 'T-2'), [])  # waits: no start yet
        self.over(h, 'T-1')
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(self.run_pass(h), [])
        self.over(h, 'T-2')
        self.assertEqual(self.run_pass(h), ['T-3'])
        self.assertEqual(h.sup._health_state['blocked'], [])
        self.assertEqual(self.queued(h), [])
        self.assertEqual(self.told, [])

    def test_a_forged_log_does_not_make_a_started_blocker_done(self):
        h = self.harness({TID: [], 'T-2': [TID]})
        h.begin()
        h.add('META|outcome|info|completed: ok')
        self.words[TID] = ('merged', True)
        self.click(h, 'T-2', wait_for_blockers=True)
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.asked, [])     # the script reads that log

    def test_its_pull_requests_are_merged_in_this_run(self):
        h = self.harness({'T-1': [], 'T-2': ['T-1']})
        self.click(h, 'T-1')
        self.run_pass(h)
        self.over(h, 'T-1', pr=('o/r', 7))
        row = {'kind': 'merge', 'tid': 'T-1', 'repo': 'o/r', 'pr': 7,
               'state': 'merged', 'observed_at': stamp(60)}
        self.click(h, 'T-2', wait_for_blockers=True)
        for wrong in ({'tid': 'T-9'}, {'pr': 8}, {'state': 'closed'},
                      {'observed_at': '2026-01-01T00:00:00Z'},
                      {'kind': 'x'}):
            self.merged[:] = [{**row, **wrong}]
            self.assertEqual(self.run_pass(h), [], wrong)
        self.assertEqual(h.sup._blocked['T-2'], [('T-1', 'NOT_MERGED')])
        self.merged[:] = [row]
        self.assertEqual(self.run_pass(h), ['T-2'])

    def test_one_that_fleetd_could_not_verify_is_not_merged(self):
        h = self.harness()
        h.begin()
        self.over(h, TID)
        self.assertEqual(h.rec.done_of(TID, []), 'done')
        for name, value in (('prs_seen', [('o/r', 7)]),
                            ('prs_seen_over', 1)):
            facts = h.rec.index.ticket(TID)
            before = getattr(facts, name)
            setattr(facts, name, value)
            self.assertEqual(h.rec.done_of(TID, []), 'not-done', name)
            setattr(facts, name, before)

    def test_a_cancelled_blocker_is_never_done(self):
        h = self.harness({'T-1': [], 'T-2': ['T-1']})
        self.click(h, 'T-1')
        self.run_pass(h)
        self.over(h, 'T-1')
        self.manifests['T-1'] = {'stage': 'Canceled'}
        self.click(h, 'T-2', wait_for_blockers=True)
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(h.sup._blocked['T-2'], [('T-1', 'CANCELLED')])

    def test_one_of_another_ledger_asks_the_script(self):
        """At most once a minute, however many tickets wait for it."""
        h = self.harness({'T-2': ['OLD-1'], 'T-3': ['OLD-1']})
        self.click(h, 'T-2', wait_for_blockers=True)
        self.click(h, 'T-3', wait_for_blockers=True)
        for word, code in (('cancelled', 'CANCELLED'),
                           ('not-complete', 'NOT_DONE'),
                           ('open', 'NOT_MERGED'), ('', 'NOT_KNOWN'),
                           ('merged', 'NOT_KNOWN')):
            self.words['OLD-1'] = (word, False)
            del self.asked[:]
            self.assertEqual(self.run_pass(h), [])
            self.assertEqual(h.sup._blocked['T-3'], [('OLD-1', code)])
            self.assertEqual(self.asked, ['OLD-1'])
            h.passes()                       # within the minute
            self.assertEqual(self.asked, ['OLD-1'])
        self.words['OLD-1'] = ('merged', True)
        self.assertEqual(self.run_pass(h), ['T-2', 'T-3'])

    def test_an_unreadable_list_waits(self):
        h = self.harness()
        self.click(h, 'T-2', wait_for_blockers=True)
        for manifest in (None, [], {'blocked_by': 'T-1'},
                         {'blocked_by': [1]}, {'blocked_by': ['../x']}):
            self.manifests['T-2'] = manifest
            self.assertEqual(self.run_pass(h), [], manifest)
            self.assertEqual(h.sup._blocked['T-2'],
                             [('', 'BLOCKERS_UNREADABLE')])
        self.manifests['T-2'] = {'blocked_by': None}
        self.assertEqual(self.run_pass(h), ['T-2'])

    def test_an_error_waits(self):
        h = self.harness({'T-2': ['T-1']})
        h.sup._merge_poll_observations = mock.Mock(side_effect=OSError)
        self.click(h, 'T-2', wait_for_blockers=True)
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(h.sup._blocked['T-2'],
                         [('', 'BLOCKERS_UNREADABLE')])

    def test_a_person_may_start_it_anyway(self):
        """`wait_for_blockers` false, or not there, or not a truth value."""
        for more in ({'wait_for_blockers': False}, {},
                     {'wait_for_blockers': 'true'}):
            h = self.harness({'T-2': ['T-1']})
            self.click(h, 'T-2', **more)
            self.assertEqual(self.run_pass(h), ['T-2'])

    def test_a_pass_spends_ten_seconds_at_most(self):
        h = self.harness({f'T-{n}': [f'OLD-{n}'] for n in range(1, 6)})
        for n in range(1, 6):
            self.click(h, f'T-{n}', wait_for_blockers=True)

        def slow(tid, timeout):
            self.asked.append(tid)
            self.left = timeout
            self.now[0] += 6
            return 'open', False
        h.sup._blockers._merge_state = slow
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(len(self.asked), 2)
        self.assertEqual(self.left, 4)       # the call gets what is left
        self.assertEqual(h.sup._blocked['T-5'], [('', 'NOT_LOOKED_AT')])
        self.assertEqual(h.sup._blockers.open_of(
            'T-5', h.rec, list), [('', 'NOT_LOOKED_AT')])
        self.assertEqual(self.starts(h, 'T-5'), [])

    def test_too_little_time_left_is_not_an_answer(self):
        h = self.harness({'T-2': ['OLD-1', 'OLD-2']})
        self.click(h, 'T-2', wait_for_blockers=True)

        def slow(tid, timeout):
            self.asked.append(tid)
            self.now[0] += 8
            return 'merged', True
        h.sup._blockers._merge_state = slow
        self.run_pass(h)
        self.assertEqual(h.sup._blocked['T-2'], [('OLD-2', 'NOT_LOOKED_AT')])
        self.now[0] -= 999                   # the first answer still counts
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(self.asked, ['OLD-1', 'OLD-2'])

    def test_no_time_left_to_ask_whether_it_is_cancelled(self):
        h = self.harness({'T-2': ['T-1']})
        self.click(h, 'T-1')
        self.run_pass(h)
        self.over(h, 'T-1')

        def slow():
            self.now[0] += 11
            return []
        h.sup._blockers = blockers.Blockers(self.manifests.get, None,
                                            lambda: self.now[0])
        h.sup._blockers.begin_pass()
        self.assertEqual(h.sup._blockers.open_of('T-2', h.rec, slow),
                         [('T-1', 'NOT_LOOKED_AT')])

    def test_the_script_itself(self):
        """The helper against the real `manifest-read.sh`."""
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(
                gate_hold.read_merge_state('T-1', tmp, ct.CHECKOUT_LIB),
                ('not-complete', False))
            self.assertEqual(gate_hold.read_merge_state('T-1', tmp, tmp),
                             ('', False))


    def test_two_pull_requests(self):
        """Both merged, or one merged and the other one closed."""
        h = self.harness()
        h.begin()
        self.over(h, TID, pr=('o/r', 7))
        with h.rec._lock:
            h.rec.index.ticket(TID).prs_verified.append(('o/s', 8))

        def rows(*states):
            return [{'kind': 'merge', 'tid': TID, 'repo': repo, 'pr': pr,
                     'state': state, 'observed_at': stamp(60)}
                    for repo, pr, state in states]
        a, b = ('o/r', 7), ('o/s', 8)
        for states, want in (
                ([], 'not-done'), ([(*a, 'merged')], 'not-done'),
                ([(*a, 'merged'), (*b, 'open')], 'not-done'),
                ([(*a, 'merged'), (*b, 'merged')], 'done'),
                ([(*b, 'closed'), (*a, 'merged')], 'done'),
                ([(*a, 'merged'), (*b, 'closed'), (*b, 'open')], 'not-done'),
                ([(*a, 'merged'), (*a, 'open'), (*b, 'closed')], 'done'),
                ([(*a, 'closed')], 'not-done'),
                ([(*a, 'closed'), (*b, 'closed')], 'closed')):
            self.assertEqual(h.rec.done_of(TID, rows(*states)), want, states)

    def test_the_poll_looks_at_each_of_them(self):
        """The real script with a `gh` of this test: the run record names
        one pull request only, as the worker writes it."""
        h = self.harness({'T-1': [], 'T-2': ['T-1']})
        del h.sup._merge_poll_observations   # the file itself
        self.click(h, 'T-1')
        self.run_pass(h)
        self.over(h, 'T-1', pr=('o/r', 7))
        with h.rec._lock:
            facts = h.rec.index.ticket('T-1')
            facts.prs_seen.append(('o/s', 8))
            facts.prs_verified.append(('o/s', 8))
            facts.since = '2026-01-01T00:00:00Z'
        h.sup._merge_poll_runs_file().write_text(json.dumps(
            {'kind': 'run', 'tid': 'T-1', 'ended_at': stamp(),
             'pr': {'repo': 'o/r', 'pr': 7}}) + '\n')
        bin_dir = h.root / 'bin'
        bin_dir.mkdir()
        gh = bin_dir / 'gh'
        gh.write_text(
            '#!/bin/sh\necho "$5#$3" >>"$GH_CALLS"\n'
            'echo "{\\"state\\":\\"MERGED\\",\\"mergedAt\\":'
            '\\"2026-12-01T00:00:00Z\\",\\"baseRefName\\":\\"main\\"}"\n')
        gh.chmod(0o755)
        calls = h.root / 'gh-calls'
        self.click(h, 'T-2', wait_for_blockers=True)
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(h.sup._blocked['T-2'], [('T-1', 'NOT_MERGED')])
        with mock.patch.object(phase_dispatch, 'ticket_auto_lib_dir',
                               lambda *a, **k: Path(ct.CHECKOUT_LIB)), \
                mock.patch.dict(os.environ, {
                    'PATH': f'{bin_dir}:{os.environ["PATH"]}',
                    'GH_CALLS': str(calls),
                    'FLEET_CONTROL_FACTS_DIR': str(h.root / 'facts')}):
            h.sup._merge_poll_sweep()
            h.sup._merge_poll_sweep()        # merged: not read again
        self.assertEqual(sorted(calls.read_text().split()),
                         ['o/r#7', 'o/s#8'])
        self.assertEqual(self.run_pass(h), ['T-2'])

    def test_the_other_pull_request_of_a_ticket_nobody_waits_for(self):
        """Once one of two is merged, the sweep's own list has the ticket no
        more: the other one is still looked at. One alone is the list's."""
        h = self.harness()
        h.begin()
        self.over(h, TID, pr=('o/r', 7))
        with h.rec._lock:
            h.rec.index.ticket(TID).since = '2026-01-01T00:00:00Z'
        self.merged[:] = [{'kind': 'merge', 'tid': TID, 'repo': 'o/r',
                           'pr': 7, 'state': 'merged',
                           'observed_at': stamp()}]
        self.assertEqual(h.sup._merge_poll_other_pairs(), [])
        with h.rec._lock:
            h.rec.index.ticket(TID).prs_verified.append(('o/s', 8))
        self.assertEqual(h.sup._merge_poll_other_pairs(), [
            f'{TID}:{pair}:2026-01-01T00:00:00Z' for pair in
            ('o/r:7', 'o/s:8')])
        # 14 days after the end, however late it was looked at.
        for days, pairs in ((13, 2), (15, 0)):
            with h.rec._lock:
                h.rec.index.ticket(TID).done_at = stamp(-days * 86400)
            self.assertEqual(len(h.sup._merge_poll_other_pairs()), pairs)
        with h.rec._lock:                    # a run that goes on: its start
            h.rec.index.ticket(TID).done_at = ''
        for days, pairs in ((13, 2), (15, 0)):
            with h.rec._lock:
                h.rec.index.starts[TID]['ts'] = stamp(-days * 86400)
            self.assertEqual(len(h.sup._merge_poll_other_pairs()), pairs)
        h.sup._blocked = {'T-2': [(TID, 'NOT_MERGED')]}  # somebody waits
        self.assertEqual(len(h.sup._merge_poll_other_pairs()), 2)
        h.sup._blocked = {}
        with h.rec._lock:
            h.rec.index.ticket(TID).done_at = stamp()
        self.merged[0]['observed_at'] = stamp(-20 * 86400)
        self.assertEqual(h.sup._merge_poll_other_pairs(), [])
        h.sup._facts = None
        self.assertEqual(h.sup._merge_poll_other_pairs(), [])

    def test_one_notice_for_what_needs_a_person(self):
        """Per ticket and code, also after a restart, until the ticket
        waits no more."""
        h = self.harness({'T-2': ['OLD-1'], 'T-3': ['OLD-1', 'OLD-2'],
                          'T-4': 'x', 'T-5': ['OLD-3']})
        self.words.update({'OLD-1': ('closed', False),
                           'OLD-2': ('merged-other-base', False),
                           'OLD-3': ('open', False)})
        old = h.sup._blockers
        for tid in ('T-2', 'T-3', 'T-4', 'T-5'):
            self.click(h, tid, wait_for_blockers=True)
        for _ in range(3):
            self.run_pass(h)
        told = sorted((tid, text.rsplit('Code: ')[-1])
                      for tid, text in self.told)
        self.assertEqual(told, [
            ('T-2', 'PR_CLOSED.'), ('T-3', 'PR_CLOSED.'),
            ('T-3', 'PR_OTHER_BASE.'), ('T-4', 'BLOCKERS_UNREADABLE.')])
        self.assertIn('OLD-1', self.told[0][1])
        self.restart(h)
        h.sup._blockers = old
        h.prefetch('T-2')
        h.passes()
        self.run_pass(h)
        self.assertEqual(len(self.told), 4)
        self.words['OLD-1'] = ('cancelled', False)
        self.run_pass(h)
        self.assertEqual(sorted(t for t, _ in self.told[4:]), ['T-2', 'T-3'])
        self.words['OLD-1'] = ('merged', True)
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(sorted(h.sup._spawn_holds._blocked_told),
                         ['T-3', 'T-4'])
        sup_mod._queue_file_path(h.state_dir).unlink()   # nobody waits now
        self.run_pass(h)
        self.assertEqual(h.sup._spawn_holds._blocked_told, {})

    def test_tickets_that_wait_for_each_other(self):
        for ring in (['T-1'], ['T-1', 'T-2'], ['T-1', 'T-2', 'T-3']):
            on = {tid: [ring[i - 1]] for i, tid in enumerate(ring)}
            h = self.harness({**on, 'T-9': ['T-1']})
            del self.told[:]
            for tid in (*ring, 'T-9'):
                self.click(h, tid, wait_for_blockers=True)
            for _ in range(3):
                self.assertEqual(self.run_pass(h), [])
            self.assertEqual(h.sup._health_state['blocked'], [
                *({'tid': tid, 'blockers': [
                    {'tid': on[tid][0], 'code': 'WAIT_CIRCLE'}]}
                  for tid in ring),
                # Not in the circle: it only waits for one that is.
                {'tid': 'T-9', 'blockers': [
                    {'tid': 'T-1', 'code': 'NOT_DONE'}]}])
            (tid, text), = self.told
            self.assertEqual(tid, 'T-1')
            self.assertIn(', '.join(ring), text)
            self.assertIn('WAIT_CIRCLE', text)
            # A person starts one itself: the others follow.
            sup_mod._queue_file_path(h.state_dir).unlink()
            for tid in ring[1:]:
                self.click(h, tid, wait_for_blockers=True)
            self.click(h, 'T-1')
            self.assertEqual(self.run_pass(h), ['T-1'])
            self.run_pass(h)
            self.assertNotIn('WAIT_CIRCLE',
                             str(h.sup._health_state['blocked']))

    def test_what_is_a_circle(self):
        no, gone = 'NOT_DONE', 'CANCELLED'
        for blocked, codes, told in (
                # One of the circle also waits for a ticket outside it.
                ({'A': [('B', no), ('X', no)], 'B': [('A', no)],
                  'X': [('Y', no)]},
                 {'A': ['WAIT_CIRCLE', no], 'B': ['WAIT_CIRCLE'],
                  'X': [no]}, ['A']),
                # The way back is another kind of wait: it can end.
                ({'A': [('B', gone)], 'B': [('A', no)]},
                 {'A': [gone], 'B': [no]}, ['A']),
                # Two circles.
                ({'A': [('A', no)], 'C': [('D', no)], 'D': [('C', no)]},
                 {t: ['WAIT_CIRCLE'] for t in 'ACD'}, ['A', 'C'])):
            shown, notices = blockers.circles(blocked)
            self.assertEqual({t: [c for _, c in found]
                              for t, found in shown.items()}, codes)
            self.assertEqual([t for t in sorted(notices) if notices[t]],
                             told)

    def test_a_notice_that_is_not_sent_is_due_again(self):
        h = self.harness({'T-2': 'x'})
        self.click(h, 'T-2', wait_for_blockers=True)
        h.sup._notify_control = lambda *a: False
        self.run_pass(h)
        self.assertEqual(h.sup._spawn_holds._blocked_told, {})

    def test_each_code_that_needs_a_person_has_a_text(self):
        for code in blockers.PERSON_TEXT:
            (got, text), = blockers.person_notices(
                'T-2', [('T-1', code), ('T-9', 'NOT_DONE')])
            self.assertEqual(got, code)
            self.assertNotIn('{', text)
            self.assertNotIn('T-9', text)

    def test_a_click_on_a_stopped_epic_is_shown_and_told(self):
        h = self.harness()
        old = h.sup._blockers
        stop = h.state_dir / 'stop-EP-9.json'
        stop.write_text(json.dumps({'tickets': ['T-2']}))
        self.click(h, 'T-2')
        self.assertEqual(self.run_pass(h), [])
        self.restart(h)
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(h.sup._health_state['blocked'], [
            {'tid': 'T-2', 'blockers': [
                {'tid': 'EP-9', 'code': 'EPIC_STOPPED'}]}])
        self.assertEqual(len(self.told), 1)
        self.assertIn('EP-9', self.told[0][1])
        stop.unlink()
        h.sup._blockers = old
        h.prefetch('T-2')
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(h.sup._health_state['blocked'], [])

    def test_a_blocker_that_never_started_is_not_done(self):
        """Its log can say so: the script is not asked for one that fleetd
        knows has not started, whoever wrote its entry."""
        for how in ('clicked', 'nobody', 'dropped', 'cancelled'):
            h = self.harness({'T-2': ['T-1'], 'T-3': ['T-2']})
            self.words.update({'T-1': ('open', False),
                               'T-2': ('merged', True)})
            self.click(h, 'T-3', wait_for_blockers=True)
            if how == 'clicked':
                self.click(h, 'T-2', wait_for_blockers=True)
            elif how == 'nobody':            # seen before it is dropped
                self.put(h, {'tid': 'T-2'})
            else:
                h.sup._spawn_holds.drop('T-2')
            if how == 'cancelled':
                self.manifests['T-2'] = {'stage': 'Canceled'}
            self.assertEqual(self.run_pass(h), [], how)
            self.assertNotIn('T-2', self.asked)
            self.assertEqual(h.sup._blocked['T-3'], [
                ('T-2', 'CANCELLED' if how == 'cancelled' else 'NOT_DONE')])


class LogIsNotAsked(_Case):
    """Managed: no log line ends a run or removes an entry."""

    DONE = 'META|outcome|info|completed: ok'

    def test_a_click_is_not_swallowed(self):
        h = self.harness()
        self.click(h)
        h.passes()
        h.sup._children.remove(TID)
        h.add(self.DONE)
        self.click(h, offset=60)
        h.passes()
        self.assertEqual((len(self.starts(h)), len(h.forks)), (2, 2))

    def test_nor_fleetds_own_entry(self):
        h = self.harness()
        h.begin()
        h.add(self.DONE)
        self.put(h, {'tid': TID, 'reason': 'enforce-resume'})
        seen = []
        real = h.sup._dispatch_from_locked
        with mock.patch.object(
                h.sup, '_dispatch_from_locked',
                lambda tid, step, *a: seen.append(step)
                or real(tid, step, *a)):
            h.passes()
        # No place is stored, and the log's is `done`: through the gate.
        self.assertEqual(seen, [facts_mod.ADOPT_FLOOR])
        self.assertEqual((len(h.forks), h.waits()), (1, ''))

    def moved_on(self, h):
        """Whether fleetd takes the next step when a worker wrote that line
        and exits."""
        h.prefetch()
        h.queue()
        self.assertEqual(len(h.forks), 1)
        moved = []
        with mock.patch.object(h.sup, '_advance_phase_dispatch_locked',
                               lambda tid, *a: moved.append(tid)):
            h.worker((*ct.APPRAISE, self.DONE), 'PASS')
        return moved == [TID]

    def test_nor_the_next_step(self):
        h = self.harness()
        h.begin()
        self.assertTrue(self.moved_on(h))

    def test_not_managed_the_next_step_is_not_taken(self):
        self.assertFalse(self.moved_on(self.harness(deployment=m.TWO_USER)))

    def test_the_end_in_the_ledger_is_the_end(self):
        h = self.harness()
        h.begin()
        h.observe()
        self.assertFalse(h.sup._ticket_over_locked(TID))
        self.finish(h)
        self.assertTrue(h.sup._ticket_over_locked(TID))

    def test_a_cancelled_ticket_is_told_and_does_not_run(self):
        """Its manifest is a worker's file too, so never in silence."""
        h = self.harness()
        h.begin()
        stage = {'stage': 'Canceled'}
        with mock.patch.object(h.sup, '_facts_manifest', lambda tid: stage):
            h.sup._blockers = blockers.Blockers(
                h.sup._facts_manifest, None)
            self.assertTrue(h.sup._ticket_over_locked(TID))
            h.sup._spawn_hold_pass()
            self.assertEqual(len(self.told), 1)  # with nothing queued
            self.put(h, {'tid': TID})
            h.passes()
            self.assertEqual((h.forks, self.queued(h)), ([], []))
            self.assertEqual(len(self.told), 1)  # fleetd's own: once
            for offset in (5, 6, 6, 7):          # a person's: each click
                self.click(h, offset=offset)
                h.passes(2)
                self.assertEqual((h.forks, self.queued(h)), ([], []))
            self.put(h, {'tid': TID})
            h.passes()
        self.assertEqual(self.told, 5 * [
            (TID, spawn_hold.dropped_text(TID, 'TICKET_CANCELLED'))])

    def test_the_stage_is_put_right_and_clicked_at_once(self):
        """The answer of the last minute drops no click."""
        h = self.harness()
        stage = {'stage': 'Canceled'}
        with mock.patch.object(h.sup, '_facts_manifest', lambda tid: stage):
            h.sup._blockers = blockers.Blockers(h.sup._facts_manifest, None)
            self.click(h)
            h.passes()
            self.assertEqual((h.forks, len(self.told)), ([], 1))
            stage['stage'] = 'Ready'
            self.click(h, offset=20)
            h.passes()
        self.assertEqual((len(h.forks), len(self.starts(h))), (1, 1))
        self.assertEqual((len(self.told), h.sup._spawn_holds.dropped()),
                         (1, []))

    def test_an_entry_that_cannot_be_removed_is_told_once(self):
        h = self.harness()
        with mock.patch.object(h.sup, '_facts_manifest',
                               lambda tid: {'stage': 'Canceled'}):
            h.sup._blockers = blockers.Blockers(h.sup._facts_manifest, None)
            self.click(h, offset=5)
            self.click(h, offset=6)
            with mock.patch.object(sup_mod, '_remove_consumed_entries',
                                   side_effect=OSError):
                h.passes()
                told = len(self.told)
                h.passes(3)
                h.sup._ticket_over_locked(TID)  # fleetd's own word for it
                h.passes()
            self.assertEqual(len(self.told), told)
            self.assertEqual(len(self.queued(h)), 2)

    def test_not_managed_the_log_decides(self):
        h = self.harness(deployment=m.TWO_USER)
        self.assertFalse(h.sup._ticket_over_locked(TID))
        h.add(self.DONE)
        self.assertTrue(h.sup._ticket_over_locked(TID))
        h.queue()
        h.passes()
        self.assertEqual((h.forks, self.queued(h)), ([], []))


class LeftAlone(_Case):
    """A reconcile reads the log. What it does not take up is told."""
    DONE = 'META|outcome|info|completed: ok'

    def stands(self, *lines, begin=True):
        """A run at STEP_4 whose worker is gone."""
        h = self.harness()
        if begin:
            h.begin()
        h.observe()
        sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_4')
        h.add(*lines)
        return h

    def reconcile(self, h, auto='true', scope=None):
        with mock.patch.dict(os.environ, {
                'FLEET_AUTO_RESTART': auto,
                'FLEET_PIPELINE_LOG_DIR': str(h.log.parent)}):
            h.sup.reconcile_orphaned_tickets(scope)

    def cycle(self, h, n=1):
        for _ in range(n):
            h.passes()
            h.sup._merge_deferred_pass()
            h.sup._left_alone_pass()
        h.sup._spawn_hold_pass()

    def codes(self, h):
        return [row['code'] for row in h.sup._spawn_holds.dropped()]

    def test_a_forged_end_and_two_restarts(self):
        for line in (self.DONE, 'META|dead-letter|warn|reason=x',
                     'META|outcome|info|stopped: exit 1'):
            h = self.stands(line)
            del self.told[:]
            for _ in range(2):
                self.restart(h)
                self.reconcile(h)
                self.cycle(h, 2)
                self.assertEqual(self.queued(h), [], line)
                self.assertEqual(self.codes(h), ['RUN_LEFT_ALONE'], line)
                self.assertEqual(h.sup._health_state['dropped'][0]['tid'],
                                 TID)
                self.assertEqual(self.told, [(TID, spawn_hold.dropped_text(
                    TID, 'RUN_LEFT_ALONE'))], line)
            self.click(h)
            self.cycle(h)
            # Off the list, with a new start in the same run, and it runs.
            self.assertEqual([s['epoch'] for s in self.starts(h)], [1, 1])
            self.assertEqual((self.codes(h), h.waits()), ([], ''))
            self.assertIsNotNone(h.sup._children.get(TID))
            self.assertEqual(len(self.told), 1)

    def test_an_honest_log_is_queued_and_not_told(self):
        h = self.stands()
        self.restart(h)
        self.reconcile(h)
        self.assertEqual(self.queued(h), [TID])
        self.cycle(h, 2)
        self.assertEqual((self.codes(h), self.told), ([], []))

    def test_no_automatic_restart(self):
        """The default with two users: an honest ticket is left too."""
        h = self.stands()
        self.restart(h)
        self.reconcile(h, auto='false')
        self.cycle(h)
        self.assertEqual((self.codes(h), len(self.told)),
                         (['RUN_LEFT_ALONE'], 1))

    def test_after_the_reconcile_of_one_ticket(self):
        h = self.stands(self.DONE)
        self.cycle(h)
        self.assertEqual(self.codes(h), [])  # no reconcile, no question
        self.reconcile(h, scope=[TID, 'T-77'])
        self.cycle(h)
        self.assertEqual(self.codes(h), ['RUN_LEFT_ALONE'])
        self.assertEqual(h.sup._left_due, set())

    def test_a_true_end(self):
        """In the ledger: nothing to tell. Lost between the log and the
        ledger: told, for nobody can know it. Still to be written: not
        told, it is looked at again."""
        h = self.stands(self.DONE)
        self.finish(h)
        self.reconcile(h)
        self.cycle(h)
        self.assertEqual(self.codes(h), [])

        h = self.stands(self.DONE)
        self.restart(h)                      # killed before the ledger's
        self.reconcile(h)
        with mock.patch.object(h.rec, 'settle', lambda *a, **k: False):
            self.cycle(h)
            self.assertEqual(self.codes(h), [])
        with mock.patch.object(h.sup, '_enforce_ready',
                               lambda: enforce.Ready(False, 'NOT_READY')):
            self.cycle(h)
            self.assertEqual(self.codes(h), [])
        self.cycle(h)
        self.assertEqual(self.codes(h), ['RUN_LEFT_ALONE'])
        self.finish(h)
        self.cycle(h)
        self.assertEqual(self.codes(h), [])

        h = self.stands(self.DONE)           # the settle finds it
        self.reconcile(h)
        h.rec.terminal(TID, 9, 'done')
        h.sup._merge_deferred_rebuilt = True
        h.sup._left_alone_pass()
        self.assertEqual(self.codes(h), [])

    def test_what_still_goes_on_is_not_left_alone(self):
        h = self.stands(self.DONE)
        sup = h.sup
        stop = h.state_dir / 'stop-EP-9.json'
        row = mock.Mock(return_value={'tid': TID})
        for name, on, off in (
                ('stop', lambda: stop.write_text(
                    json.dumps({'tickets': [TID]})), stop.unlink),
                *((name, lambda box=box: box.__setitem__(TID, 1),
                   lambda box=box: box.pop(TID))
                  for name, box in (
                      ('park', sup._park_pending), ('reap', sup._reap_pending),
                      ('mark', sup._merge_mark_pending),
                      ('wait', sup._facts_wait_reaps),
                      ('gate', sup._facts_gate_retry),
                      ('merge', sup._merge_deferred),
                      ('redrive', sup._control_hold_redrive))),
                *((name, lambda box=box: box.add(TID),
                   lambda box=box: box.discard(TID))
                  for name, box in (('off', sup._offlock_busy),
                                    ('again', sup._reconcile_unanswered)))):
            sup._left_due = {TID}
            sup._merge_deferred_rebuilt = False
            sup._left_alone_pass()           # the waiting merges not known
            self.assertEqual((self.codes(h), sup._left_due), ([], {TID}))
            sup._merge_deferred_rebuilt = True
            on()
            sup._left_alone_pass()
            self.assertEqual((self.codes(h), sup._left_due), ([], {TID}),
                             name)
            off()
        for name, value in (
                ('_control_held_locked', 'X'), ('_log_hold_reason_locked',
                                                'link')):
            with mock.patch.object(sup, name, lambda tid, v=value: v):
                sup._left_alone_pass()
            self.assertEqual((self.codes(h), sup._left_due), ([], {TID}))
        for name, value in (('_store_ticket_hold_state', None),
                            ('_find_unreleased_human_hold', {})):
            with mock.patch.object(sup_mod, name, lambda *a, v=value: v):
                sup._left_alone_pass()
            self.assertEqual((self.codes(h), sup._left_due), ([], {TID}),
                             name)
        # A gate's hold line is no reason: no intake makes a hold of it.
        with mock.patch.object(sup_mod, '_find_unreleased_gate_hold',
                               lambda *a: {}):
            sup._left_alone_pass()
        self.assertEqual(self.codes(h), ['RUN_LEFT_ALONE'])

    def test_it_leaves_the_list(self):
        for how in ('held', 'queued', 'worker', 'cancelled'):
            h = self.stands(self.DONE)
            self.reconcile(h)
            self.cycle(h)
            self.assertEqual(self.codes(h), ['RUN_LEFT_ALONE'])
            stage = {}
            if how == 'held':
                sup_mod._store_set_hold(str(h.state_dir), TID, 'human', 'h',
                                        'r', 1)
            elif how == 'queued':
                self.put(h, {'tid': TID})
            elif how == 'worker':
                h.sup._children.add(TID, 4242, generation=1)
            else:
                stage = {'stage': 'Canceled'}
            with mock.patch.object(h.sup, '_facts_manifest',
                                   lambda tid, s=stage: s):
                h.sup._left_alone_pass()
            self.assertEqual(self.codes(h), [], how)

    def test_an_adopted_worker_is_watched_to_its_end(self):
        h = self.stands(self.DONE)
        h.sup._children.add(TID, 4242, generation=1)
        h.sup._children.get(TID)['adopted'] = True
        self.reconcile(h)
        h.sup._merge_deferred_rebuilt = True
        h.sup._left_alone_pass()
        self.assertEqual(self.codes(h), [])
        h.sup._children.remove(TID)          # no reconcile comes after it
        h.sup._left_alone_pass()
        self.assertEqual(self.codes(h), ['RUN_LEFT_ALONE'])

    def test_a_full_list_drops_nobody(self):
        h = self.stands(self.DONE)
        holds = h.sup._spawn_holds
        for n in range(spawn_hold.DROPPED_LIMIT):
            holds.drop(f'O-{n}')
        self.reconcile(h)
        h.sup._merge_deferred_rebuilt = True
        h.sup._left_alone_pass()
        self.assertNotIn('RUN_LEFT_ALONE', self.codes(h))
        holds.dropped_told('O-5')
        h.sup._left_alone_pass()
        self.assertIn('RUN_LEFT_ALONE', self.codes(h))
        self.assertNotIn('O-5', [r['tid'] for r in holds.dropped()])

    def test_not_managed_nothing_is_looked_at(self):
        h = self.harness(deployment=m.TWO_USER)
        h.add(self.DONE)
        self.reconcile(h)
        self.cycle(h)
        self.assertEqual((self.codes(h), self.told), ([], []))


class Holds(_Case):

    def hold(self, h, tid, kind):
        sup_mod._store_set_hold(str(h.state_dir), tid, 'human', 'h', 'r', 1)
        if kind != 'human':
            with contextlib.closing(sqlite3.connect(
                    store.store_path(h.state_dir))) as db, db:
                db.execute('PRAGMA ignore_check_constraints = ON')
                db.execute('UPDATE tickets SET hold_kind = ? WHERE tid = ?',
                           (kind, tid))

    def test_a_hold_of_another_ledger_is_cleared_before_any_probe(self):
        h = self.harness()
        h.begin()
        for tid, kind in ((TID, 'gate'), ('T-2', 'human'),
                          ('T-3', 'decision')):
            self.hold(h, tid, kind)
        probed = []
        with mock.patch.object(
                gate_hold, 'reconcile_hold',
                lambda table, tid, *a, **k: probed.append(tid)
                or gate_hold.GateHoldDecision(
                    gate_hold.HOLD, tid, 0, None, '', '', '')):
            h.hold_pass()
        self.assertEqual(probed, [TID])
        self.assertEqual([r['tid'] for r in
                          sup_mod._store_held_tickets(h.state_dir)], [TID])
        self.assertEqual([r['tid'] for r in h.sup._spawn_holds.dropped()],
                         ['T-2', 'T-3'])

    def test_not_known_clears_nothing(self):
        h = self.harness()
        self.hold(h, 'T-2', 'human')
        h.sup._self_check = m.self_check(False)
        with mock.patch.object(gate_hold, 'reconcile_hold') as probe:
            h.hold_pass()
        self.assertFalse(probe.called)
        self.assertTrue(sup_mod._store_ticket_is_held(h.state_dir, 'T-2'))

    def test_a_click_gets_past_an_old_hold(self):
        h = self.harness()
        self.hold(h, TID, 'human')
        self.click(h)
        h.hold_pass()
        self.assertEqual(h.sup._spawn_holds.dropped(), [])  # clicked already
        self.hold(h, TID, 'human')
        h.passes()
        self.assertEqual(len(h.forks), 1)
        self.assertEqual(self.told, [])

    def test_a_hold_of_this_run_keeps_the_entry(self):
        h = self.harness()
        h.begin()
        self.hold(h, TID, 'human')
        self.put(h, {'tid': TID})
        h.passes()
        self.assertEqual((h.forks, self.queued(h)), ([], [TID]))

    def test_no_hold_is_made_for_a_ticket_nobody_started(self):
        """It would come back after each clearing, and a person would be
        asked each time."""
        h = self.harness()
        hold = json.dumps({'parse_status': 'ok', 'reason': 'x',
                           'blocks': 'STEP_4',
                           'questions': [{'id': 'Q1', 'text': '?'}]})
        h.add(f'META|human-hold|waiting|{hold}')
        for begun in (False, True):
            if begun:
                h.begin()
            with mock.patch.object(gate_hold, 'post_human_hold_comment'), \
                    mock.patch.object(sup_mod, '_notify_hold'):
                h.sup._human_hold_intake_pass()
            self.assertEqual(
                sup_mod._store_ticket_is_held(h.state_dir, TID), begun)


class ClearHolds(_Case):
    """`python3 -m fleetd.clear_holds`."""

    hold = Holds.hold

    def run_it(self, h, *args, deployment=None):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = clear_holds.main(
                [str(h.state_dir), *args], self.env,
                deployment or m.a.NO_FILE)
        return code, out.getvalue().split(), err.getvalue()

    def harness(self, *args, **kwargs):
        h = super().harness(*args, **kwargs)
        self.env = {'TICKET_TMP_DIR': str(h.root / 'scratch')}
        # The host's own default place is not this test's business.
        real = clear_holds.pidfiles
        patch = mock.patch.object(
            clear_holds, 'pidfiles',
            lambda *a: [p for p in real(*a) if str(p) != '/tmp/fleetd.pid'])
        patch.start()
        self.addCleanup(patch.stop)
        return h

    def others(self, h):
        """Checksums of every file but the store."""
        name = store.store_path(h.state_dir).name
        return {str(p): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in h.root.rglob('*')
                if p.is_file() and not p.name.startswith(name)}

    def rows(self, h):
        with contextlib.closing(sqlite3.connect(
                store.store_path(h.state_dir))) as db:
            db.row_factory = sqlite3.Row
            return {r['tid']: dict(r) for r in
                    db.execute('SELECT * FROM tickets')}

    def test_a_kind_of_a_later_version(self):
        """Back from a version that has a third kind: after the command,
        this version's hold pass has nothing it cannot read."""
        h = self.harness()
        self.hold(h, 'T-1', 'decision')
        self.hold(h, 'T-2', 'human')
        sup_mod._store_record_position(str(h.state_dir), 'T-1', 'STEP_5')
        before, files = self.rows(h), self.others(h)
        self.assertEqual(self.run_it(h, '--dry-run')[:2],
                         (0, ['T-1', 'T-2']))
        self.assertEqual(self.rows(h), before)
        self.assertEqual(self.run_it(h)[:2], (0, ['T-1', 'T-2']))
        self.assertEqual(self.run_it(h)[:2], (0, []))
        self.assertEqual(self.others(h), files)
        after = self.rows(h)
        self.assertEqual({key for tid in before for key in before[tid]
                          if before[tid][key] != after[tid][key]},
                         {'held', 'hold_kind', 'hold_id', 'hold_reason',
                          'released_at'})
        h.sup._deployment = m.TWO_USER
        with mock.patch.object(gate_hold, 'reconcile_hold') as probe:
            h.hold_pass()
        self.assertFalse(probe.called)

    def test_managed_the_ticket_is_dropped_not_lost(self):
        """The ledger was set aside while a person was asked, and the
        command ran with fleetd stopped: once fleetd runs, the ticket is in
        `dropped` and its person is told, as after fleetd's own hold pass.
        One a person has clicked since is not told again, and one this
        ledger has a start record of (the way back) gets no mark."""
        h = self.harness()
        h.begin()                       # TID has a start record
        self.env['FLEET_CONTROL_STATE_DIR'] = str(h.state_dir)
        self.assertEqual(facts_mod.started_in_ledger(control_state.path(
            'ledger', str(h.state_dir), self.env)), {TID})
        self.hold(h, TID, 'human')
        self.hold(h, 'T-1', 'human')
        self.hold(h, 'T-2', 'decision')
        self.hold(h, 'T-3', 'human')
        self.click(h, 'T-3')
        everyone = sorted([TID, 'T-1', 'T-2', 'T-3'])
        path = control_state.path('spawn-hold', str(h.state_dir), self.env)
        self.assertEqual(self.run_it(h, '--dry-run',
                                     deployment=m.MANAGED)[:2],
                         (0, everyone))
        self.assertFalse(path.exists())
        self.assertEqual(self.run_it(h, deployment=m.MANAGED)[:2],
                         (0, everyone))
        self.assertEqual(self.rows(h)['T-1']['held'], 0)
        self.assertEqual(self.rows(h)[TID]['held'], 0)
        # fleetd starts and reads its file.
        h.sup._spawn_holds = spawn_hold.SpawnHolds(path, True)
        h.sup._blocked_health_locked()
        self.assertEqual(
            [(r['tid'], r['code']) for r in h.sup._health_state['dropped']],
            [('T-1', spawn_hold.DROPPED_CODE),
             ('T-2', spawn_hold.DROPPED_CODE)])
        self.assertEqual(h.sup._spawn_holds.dropped_notices(),
                         [('T-1', spawn_hold.dropped_text('T-1')),
                          ('T-2', spawn_hold.dropped_text('T-2'))])

    def test_managed_the_way_back_marks_no_started_ticket(self):
        h = self.harness()
        h.begin()
        self.env['FLEET_CONTROL_STATE_DIR'] = str(h.state_dir)
        self.hold(h, TID, 'decision')
        self.assertEqual(self.run_it(h, deployment=m.MANAGED)[:2], (0, [TID]))
        self.assertFalse(control_state.path(
            'spawn-hold', str(h.state_dir), self.env).exists())

    def test_managed_an_unreadable_ledger_clears_nothing(self):
        h = self.harness()
        self.env['FLEET_CONTROL_STATE_DIR'] = str(h.state_dir)
        self.hold(h, 'T-1', 'human')
        with mock.patch.object(facts_mod, 'started_in_ledger',
                               return_value=None):
            code, out, err = self.run_it(h, deployment=m.MANAGED)
        self.assertEqual((code, out), (1, []))
        self.assertIn('ledger cannot be read', err)
        self.assertTrue(sup_mod._store_ticket_is_held(h.state_dir, 'T-1'))

    def test_managed_no_mark_written_nothing_cleared(self):
        h = self.harness()
        self.env['FLEET_CONTROL_STATE_DIR'] = str(h.state_dir)
        self.hold(h, 'T-1', 'human')
        with mock.patch.object(spawn_hold.SpawnHolds, 'save',
                               return_value=False):
            code, out, err = self.run_it(h, deployment=m.MANAGED)
        self.assertEqual((code, out), (1, []))
        self.assertIn('nothing was cleared', err)
        self.assertTrue(sup_mod._store_ticket_is_held(h.state_dir, 'T-1'))

    def test_not_managed_writes_no_mark(self):
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        self.assertEqual(self.run_it(h, deployment=m.TWO_USER)[:2],
                         (0, ['T-1']))
        self.assertFalse(control_state.path(
            'spawn-hold', str(h.state_dir), self.env).exists())

    def test_not_while_fleetd_runs(self):
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        named = h.root / 'named.pid'
        self.env['FLEETD_PIDFILE'] = str(named)
        for path in (named, h.state_dir / 'fleetd.pid',
                     h.root / 'scratch' / 'fleetd.pid'):
            path.write_text('1\n')
            with open(path) as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                self.assertEqual(self.run_it(h)[0], 3, path)
                self.assertEqual(self.run_it(h, '--dry-run')[0], 3, path)
        self.assertTrue(sup_mod._store_ticket_is_held(h.state_dir, 'T-1'))
        self.assertEqual(self.run_it(h)[0], 0)

    def test_not_while_a_fleetd_with_its_lock_elsewhere_runs(self):
        """A fleetd started with `--pidfile`, or with `FLEETD_PIDFILE` in
        its own environment only, holds none of the locks this command
        looks at. Its switch file in the state directory names it."""
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        elsewhere = h.root / 'run' / 'fleetd.pid'
        elsewhere.parent.mkdir()
        elsewhere.write_text(f'{os.getpid()}\n')
        before = self.rows(h)
        with open(elsewhere) as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            h.sup.queue_waits_switch_write()     # as `run` does at start
            for args in ((), ('--dry-run',)):
                code, out, err = self.run_it(h, *args)
                self.assertEqual((code, out), (3, []), args)
                self.assertIn('fleetd-queue-waits.on', err)
            self.assertEqual(self.rows(h), before)
            h.sup.queue_waits_switch_remove()    # fleetd stops
            self.assertEqual(self.run_it(h)[:2], (0, ['T-1']))

    def test_not_while_a_fleetd_holds_the_lock_of_the_store(self):
        """A running fleetd holds a lock beside the store, whatever its
        pidfile is and whether or not its switch file was written."""
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        path = store.lock_path(h.state_dir)
        self.assertEqual(path.parent, store.store_path(h.state_dir).parent)
        before = self.rows(h)
        lock = sup_mod.StoreLock(path)
        lock.acquire()                           # as `run` does at start
        try:
            for args in ((), ('--dry-run',)):
                code, out, err = self.run_it(h, *args)
                self.assertEqual((code, out), (3, []), args)
                self.assertIn(str(path), err)
            self.assertEqual(self.rows(h), before)
        finally:
            lock.release()                       # fleetd stops
        self.assertEqual(self.run_it(h, '--dry-run')[:2], (0, ['T-1']))
        self.assertEqual(self.run_it(h)[:2], (0, ['T-1']))

    def test_a_fleetd_with_its_lock_elsewhere_does_not_start_meanwhile(self):
        """The command holds the lock of the store while it writes, so a
        fleetd that starts then stops, wherever its pidfile is."""
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        path = store.lock_path(h.state_dir)
        self.assertFalse(path.exists())
        self.assertEqual(self.run_it(h, '--dry-run')[0], 0)
        self.assertFalse(path.exists())          # a dry run writes nothing
        real, seen = store.FleetStore.clear_holds, []

        def spy(*args, **kwargs):
            starting = sup_mod.Supervisor(
                state_dir=str(h.state_dir), spawn_enabled=False,
                pidfile=str(h.root / 'elsewhere.pid'))
            err = io.StringIO()
            try:
                with contextlib.redirect_stderr(err):
                    starting.acquire_lock()
                seen.append('started')
                starting.release_lock()
            except SystemExit:
                seen.append(err.getvalue())
                # The pidfile's lock was given back.
                self.assertIsNone(starting._lock.hold_fd)
            return real(*args, **kwargs)
        with mock.patch.object(store.FleetStore, 'clear_holds', spy):
            self.assertEqual(self.run_it(h)[:2], (0, ['T-1']))
        self.assertEqual(len(seen), 1)
        self.assertIn('Refusing to start', seen[0])
        self.assertIn(str(path), seen[0])
        # Afterwards it starts, and a second fleetd on this store does not.
        first = sup_mod.Supervisor(state_dir=str(h.state_dir),
                                   spawn_enabled=False,
                                   pidfile=str(h.root / 'elsewhere.pid'))
        second = sup_mod.Supervisor(state_dir=str(h.state_dir),
                                    spawn_enabled=False,
                                    pidfile=str(h.root / 'other.pid'))
        first.acquire_lock()
        try:
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o600)
            with contextlib.redirect_stderr(io.StringIO()), \
                    self.assertRaises(SystemExit):
                second.acquire_lock()
            self.assertIsNone(second._lock.hold_fd)
        finally:
            first.release_lock()
        second.acquire_lock()
        second.release_lock()

    def test_a_lock_of_the_store_that_cannot_be_looked_at(self):
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        store.lock_path(h.state_dir).symlink_to(h.root / 'elsewhere')
        for args in ((), ('--dry-run',)):
            self.assertEqual(self.run_it(h, *args)[0], 3, args)
        self.assertFalse((h.root / 'elsewhere').exists())
        self.assertTrue(sup_mod._store_ticket_is_held(h.state_dir, 'T-1'))

    def test_a_switch_file_and_no_fleetd(self):
        """A switch file a crash left names a process that is gone, and one
        that is no file cannot be looked at."""
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        switch = h.state_dir / 'fleetd-queue-waits.on'
        gone = subprocess.Popen([sys.executable, '-c', 'pass'])
        gone.wait()
        for text in (f'FLEETD_PID={gone.pid}\nFLEETD_START=1\n',
                     f'FLEETD_PID={os.getpid()}\nFLEETD_START=1\n',
                     'not a switch\n'):
            switch.write_text(text)
            self.assertEqual(self.run_it(h, '--dry-run')[:2],
                             (0, ['T-1']), text)
        switch.unlink()
        switch.symlink_to(h.root / 'elsewhere')
        self.assertEqual(self.run_it(h)[0], 3)
        self.assertTrue(sup_mod._store_ticket_is_held(h.state_dir, 'T-1'))

    def test_no_fleetd_starts_while_it_works(self):
        h = self.harness()
        self.hold(h, 'T-1', 'human')
        pid = h.state_dir / 'fleetd.pid'
        pid.write_text('1\n')
        real, free = store.FleetStore.clear_holds, []

        def spy(*args, **kwargs):
            with open(pid) as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    free.append(True)
                except OSError:
                    free.append(False)
            return real(*args, **kwargs)
        with mock.patch.object(store.FleetStore, 'clear_holds', spy):
            self.assertEqual(self.run_it(h)[0], 0)
        self.assertEqual(free, [False])
        with open(pid) as lock:              # and free again after it
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

    def test_a_pidfile_that_cannot_be_looked_at(self):
        h = self.harness()
        (h.state_dir / 'fleetd.pid').symlink_to(h.root / 'elsewhere')
        self.assertEqual(self.run_it(h)[0], 3)

    def test_other_answers(self):
        h = self.harness()
        for path in h.state_dir.glob(
                store.store_path(h.state_dir).name + '*'):
            path.unlink()
        code, out, err = self.run_it(h)
        self.assertEqual((code, out), (4, []))
        self.assertIn('no store in', err)
        store.store_path(h.state_dir).write_text('not a database' * 100)
        self.assertEqual(self.run_it(h)[0], 1)
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(clear_holds.main([str(h.root / 'no')]), 2)


class Limits(_Case):
    """`resolve_loop_counters` counts from the latest start record."""

    WARN = f'{ct.TS}|PR-REVIEW|pr-review|done|WARN'
    FAIL = f'{ct.TS}|VERIFY|verify|fail|red'

    def count(self, lines, **kw):
        return phase_dispatch.resolve_loop_counters(lines, **kw)

    def test_from_the_line_of_the_start(self):
        lines = [self.WARN, self.FAIL, self.WARN]
        self.assertEqual(self.count(lines)['ITERATION'], 2)
        got = self.count(lines, since_line=2)
        self.assertEqual((got['ITERATION'], got['VERIFY_ATTEMPTS']), (1, 0))
        self.assertEqual(
            self.count(lines, since_line=3)['ITERATION'], 0)
        # Shorter than at the start: another log, all of it counts.
        self.assertEqual(self.count(lines, since_line=4)['ITERATION'], 2)

    def test_the_control_file_names_whole_file_lines(self):
        """A reset at line 4 of the file takes away the failure there."""
        lines = [self.FAIL] * 4 + [f'{ct.TS}|VERIFY|verify|waiting|',
                                   self.FAIL]
        self.assertEqual(self.count(
            lines, since_line=3)['VERIFY_ATTEMPTS'], 2)
        self.assertEqual(self.count(
            lines, ctl_lines=['reset|4'], since_line=3)['VERIFY_ATTEMPTS'], 1)

    def test_fleetds_own_lines_from_the_time_of_the_start(self):
        noted = [f'{when}|PR-REVIEW|pr-review|done|WARN' for when in (
            '2026-12-01T00:00:00Z', '2026-12-02T00:00:00Z')]
        self.assertEqual(self.count([], noted_lines=noted)['ITERATION'], 2)
        self.assertEqual(self.count(
            [], noted_lines=noted,
            since_ts='2026-12-02T00:00:00Z')['ITERATION'], 1)

    def test_each_caller_passes_the_start(self):
        source = (HERE.parent / 'supervisor.py').read_text()
        self.assertEqual(source.count('resolve_loop_counters('), 1)
        h = self.harness()
        h.add('PR-REVIEW|pr-review|done|WARN')
        lines = h.log.read_text().splitlines()

        def count():
            return h.sup._loop_counters(TID, lines, str(h.log))['ITERATION']
        self.assertEqual(count(), 1)
        self.click(h)
        h.passes()
        self.assertEqual(self.starts(h)[0]['log_lines'], len(lines))
        self.assertEqual(count(), 0)
        h.sup._deployment = m.TWO_USER
        self.assertEqual(count(), 1)

    def test_with_no_start_lines_are_numbered_as_awk_numbers_them(self):
        """A form feed in a message must not move the control file's
        line numbers: a recorded crash is no failed attempt."""
        h = self.harness()
        with open(h.log, 'a', encoding='utf-8') as out:
            out.write('T|META|note|info|a\x0cb\u2028c\n'
                      'T|VERIFY|verify|waiting|\n'
                      'T|VERIFY|verify|fail|zombie-detected: VERIFY verify\n')
        number = h.log.read_text(encoding='utf-8').count('\n')
        Path(f'{h.log}.verify-ctl').write_text(f'synthetic|{number}\n')
        self.assertEqual(h.sup._loop_counters(
            TID, sup_mod._log_lines(h.log), str(h.log))['VERIFY_ATTEMPTS'], 0)

    def test_a_half_written_last_line_is_not_before_the_start(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'x.log'
            log.write_text('a\nb\nhalf')
            self.assertEqual(sup_mod._count_whole_lines(log), 2)
            self.assertEqual(sup_mod._count_whole_lines(
                Path(tmp) / 'none'), 0)

    def test_lines_are_counted_as_they_are_read(self):
        """Or a click would leave old lines in the limits."""
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'x.log'
            for text, whole in (('a\u2028b\x0cc\nd\n', 4), ('', 0),
                                ('a\u2028b\nhalf', 2), ('half', 0)):
                log.write_text(text, encoding='utf-8')
                self.assertEqual(sup_mod._count_whole_lines(log), whole)
                self.assertEqual(len(sup_mod._log_lines(log)),
                                 whole + text.endswith('half'))


class Dispatch(_Case):

    def post(self, h):
        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        sent = []
        handler._send_json = lambda code, body: sent.append((code, body))
        handler._require_epic_id = lambda: {'epic_id': 'INIT-1'}
        handler.supervisor = h.sup
        with mock.patch.object(h.sup, 'dispatch_epic',
                               return_value={}) as run:
            handler._handle_dispatch()
        self.text = sent[0][1].get('message', '')
        return sent[0][0], sent[0][1].get('error'), run.called

    def test_post_dispatch_refuses(self):
        h = self.harness()
        for deployment in (m.MANAGED, m.BAD):
            h.sup._deployment = deployment
            self.assertEqual(self.post(h), (409, 'USE_DASHBOARD', False))
            # With a bad file the dashboard cannot start it either.
            self.assertEqual('deployment.json' in self.text,
                             deployment is m.BAD)
        h.sup._deployment = m.TWO_USER
        self.assertEqual(self.post(h), (200, None, True))


class FailedFork(_Case):

    def test_its_number_stays_in_the_run_that_ended(self):
        """The start was recorded, the fork failed, and the run ended with
        no other worker. The number is in the ledger only."""
        for outcome in (0, 1):
            h = self.harness()
            self.click(h)
            h.passes()
            h.observe()
            h.sup._children.remove(TID)
            number = h.sup._resolve_generation(TID)
            self.assertEqual(h.rec.record_spawn_now(
                TID, 'STEP_5', number, None), '')
            h.sup._facts_terminal(TID, outcome)
            h.drain()
            self.assertEqual(h.sup._resolve_generation(TID), number + 1)
            if outcome:
                continue
            self.assertEqual(h.rec.index.ticket(TID).terminal_gen, number)
            self.click(h, offset=60)
            with mock.patch.object(h.sup, '_dispatch_phase_locked',
                                   lambda *a: False):
                h.passes()
            self.assertEqual(h.rec.epoch_of(TID), 2)
            self.assertFalse(h.rec.spawned_in_run(TID))


class LedgerSetAside(_Case):
    """Task 3.7: the mark does not lift a person's "no", so without the
    ledger nothing may go on by itself."""

    def rejected(self):
        h = self.harness()
        self.click(h)
        h.passes()
        h.observe()
        h.approve('deny')
        self.step(h, 'STEP_4')
        return h

    def test_the_ledger_alone(self):
        for old in ({}, {'by': 'person', 'timestamp': stamp(-60)},
                    {'reason': 'merge-waits'}, {'reason': 'reap-resume'}):
            h = self.rejected()
            forks = len(h.forks)
            self.put(h, {'tid': TID, **old})
            self.restart(h, ledger=False)
            h.hold_pass()
            h.passes(3)
            self.assertEqual(len(h.forks), forks, old)
            self.assertEqual(self.starts(h), [])
            self.assertEqual([r['tid'] for r in
                              h.sup._spawn_holds.dropped()], [TID])

            seen = []
            real = h.sup._dispatch_phase_locked

            def spy(*args):
                seen.append(h.position())
                return real(*args)
            h.ran.write_text('')
            self.click(h, offset=60)
            with mock.patch.object(h.sup, '_dispatch_phase_locked', spy):
                h.passes()
            self.assertEqual(len(self.starts(h)), 1)
            self.assertEqual(seen[0], facts_mod.ADOPT_FLOOR)
            self.assertIn('gate-check.sh', h.ran.read_text())

    def test_the_store_alone_is_lost(self):
        """The ledger is kept. The generation files are not in the store:
        the numbers go on. With the files gone too, the ledger has them."""
        for files_too in (False, True):
            h = self.harness()
            self.click(h)
            h.passes()
            for _ in range(3):                   # more generations
                h.sup._children.remove(TID)
                self.put(h, {'tid': TID, 'reason': 'reconcile'})
                h.passes()
            self.finish(h)
            last = h.rec.last_generation(TID)
            self.assertGreater(last, 3)
            self.restart(h, store_too=True, files_too=files_too)
            self.assertEqual(h.sup._resolve_generation(TID), last + 1)
            # Refused again and again: not a new number each time.
            self.assertEqual(h.sup._resolve_generation(TID), last + 1)
            self.click(h, offset=60)
            h.passes()
            self.assertEqual([s['epoch'] for s in self.starts(h)], [1, 2])
            self.assertGreater(h.rec.last_generation(TID), last)
            # It counts as this run's, so a step back to the gate is made
            # once and not for ever.
            facts = h.rec.index.ticket(TID)
            self.assertGreater(h.rec.last_generation(TID),
                               facts.floor_gen or 0)


    def test_the_state_is_lost_in_the_middle_of_a_run(self):
        """The run goes on, through the gate again. The log of the worker
        says it was far past it, and is not believed."""
        h = self.harness()
        self.click(h)
        h.passes()
        self.step(h, 'STEP_5')
        h.add('EXEC|exec|done|', 'GATE|gate|done|auto-approved',
              'IMPLEMENT|implement|done|', 'VERIFY|verify|done|')
        self.restart(h, store_too=True, files_too=True)
        before = len(h.spawn_records())
        h.ran.write_text('')
        self.put(h, {'tid': TID, 'reason': 'reconcile'})
        h.passes()
        self.assertEqual(len(self.starts(h)), 1)
        self.assertIn('gate-check.sh', h.ran.read_text())
        self.assertNotIn('STEP_5', [
            position for position, _gen in h.spawn_records()[before:]])


class NotManaged(_Case):

    def test_everything_shared_is_as_it_was(self):
        """Against a recording of the version before this slice."""
        want = json.loads((HERE / 'fixtures'
                           / 'enforce-start-unmanaged.json').read_text())
        got = _unmanaged_start_trace.trace()
        for key in want:
            self.assertEqual(got[key], want[key], key)
        self.assertEqual(set(got), set(want))

    def test_a_two_user_fleetd_asks_nothing_of_this(self):
        h = self.harness(deployment=m.TWO_USER)
        with mock.patch.multiple(
                h.rec, settle=mock.DEFAULT, start_of=mock.DEFAULT,
                record_start=mock.DEFAULT, done_of=mock.DEFAULT,
                last_generation=mock.DEFAULT) as asked:
            h.queue()
            h.hold_pass()
            h.sup._human_hold_intake_pass()
            for name, call in asked.items():
                self.assertFalse(call.called, name)
        self.assertEqual(len(h.forks), 1)


if __name__ == '__main__':
    unittest.main()
