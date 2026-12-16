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
from fleetd import facts as facts_mod  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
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

        def word(tid):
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
                {'tid': 'T-2', 'code': 'NOT_KNOWN'}]}])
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

        def slow(tid):
            self.asked.append(tid)
            self.now[0] += 6
            return 'open', False
        h.sup._blockers._merge_state = slow
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(len(self.asked), 2)
        self.assertEqual(h.sup._blocked['T-5'], [('', 'NOT_LOOKED_AT')])

    def test_the_script_itself(self):
        """The helper against the real `manifest-read.sh`."""
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(
                gate_hold.read_merge_state('T-1', tmp, ct.CHECKOUT_LIB),
                ('not-complete', False))
            self.assertEqual(gate_hold.read_merge_state('T-1', tmp, tmp),
                             ('', False))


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
        for tid, kind in ((TID, 'human'), ('T-2', 'human'),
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

    def run_it(self, h, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = clear_holds.main([str(h.state_dir), *args], self.env)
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
        self.assertEqual((code, out), (0, []))
        self.assertIn('nothing is held', err)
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

    def test_a_half_written_last_line_is_not_before_the_start(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / 'x.log'
            log.write_text('a\nb\nhalf')
            self.assertEqual(sup_mod._count_whole_lines(log), 2)
            self.assertEqual(sup_mod._count_whole_lines(
                Path(tmp) / 'none'), 0)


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
        return sent[0][0], sent[0][1].get('error'), run.called

    def test_post_dispatch_refuses(self):
        h = self.harness()
        for deployment in (m.MANAGED, m.BAD):
            h.sup._deployment = deployment
            self.assertEqual(self.post(h), (409, 'USE_DASHBOARD', False))
        h.sup._deployment = m.TWO_USER
        self.assertEqual(self.post(h), (200, None, True))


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
