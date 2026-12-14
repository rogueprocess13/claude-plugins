"""fleetd with FLEET_CONTROL_FACTS on records control facts (control-
recorded-facts, slice 2), and with it off loads nothing and records nothing.

Drives the real Supervisor through `_cycle_trace.Harness` (fake spawn
backend, stubbed gate and flow scripts) with the recorder made synchronous,
so every boundary's records are in the ledger when the step returns.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_facts_supervisor.py -v
"""

import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd.tests import _cycle_trace as ct  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402


class FactsHarness(ct.Harness):
    """The cycle-trace harness with the flag on and a synchronous
    recorder. fleetd's GitHub read (`facts.read_pr_gh`) is replaced by one
    that refuses (returns None, so nothing verifies) and records the call,
    unless `real_pr_read` (a test that stubs `helper.run_helper` itself):
    no test of this harness can reach `gh`."""

    def __init__(self, complexity, flag=True, real_pr_read=False):
        super().__init__(complexity)
        self.flag = flag
        self.real_pr_read = real_pr_read
        self.pr_reads = []
        self.directive_reads = []

    def _refuse_directive(self, tid, timeout=None):
        self.directive_reads.append(tid)
        return None

    def _refuse_pr_read(self, repo, number, timeout=None):
        self.pr_reads.append((repo, number))
        return None

    def _env(self):
        super()._env()
        if self.flag:
            os.environ['FLEET_CONTROL_FACTS'] = 'true'

    def __enter__(self):
        super().__enter__()
        # No ledger on the main loop in production; here the recorder runs
        # in this thread so a test can read what each boundary recorded.
        self._stack.callback(self._clear_dir)
        if not self.real_pr_read:
            from fleetd import facts as facts_mod
            self._stack.enter_context(mock.patch.object(
                facts_mod, 'read_pr_gh', self._refuse_pr_read))
        # The directive fetch (slice 6a) never reaches the tracker here:
        # it answers `failed` (nothing recorded) and records the call.
        from fleetd import facts as facts_mod
        self._stack.enter_context(mock.patch.object(
            facts_mod, 'read_directive', self._refuse_directive))
        self.rec = self.sup.control_facts_start(threaded=False)
        return self

    def _clear_dir(self):
        sup_mod._control_lines.uninstall()
        sup_mod._CONTROL_FACTS_DIR = None
        os.environ.pop(sup_mod.CONTROL_FACTS_DIR_SETTING, None)

    def drain(self):
        if self.rec is not None:
            self.rec.drain_once()

    def worker(self, *a, **kw):
        super().worker(*a, **kw)
        self.drain()

    def queue(self, *a, **kw):
        # Slice 6b-B1: a queued ticket waits for its first directive fetch
        # of this process (one drain pass); the harness's recorder runs in
        # this thread, so the fetch is made here first, as the background
        # drain would between two cycles.
        self.prefetch()
        super().queue(*a, **kw)
        self.drain()

    def prefetch(self, tid=None):
        """The dispatch fetch of `tid` (default the harness ticket), made
        and applied now (flag on only)."""
        if self.rec is not None:
            self.rec.directive_precheck(tid or ct.TID)
            self.rec.drain_once()

    def records(self):
        from fleetd import ledger as lg
        found = lg.scan(str(control_state.path('ledger',
                                               str(self.state_dir))))
        assert found.error is None, found.error
        return found.records

    def facts_file(self):
        path = (control_state.path('facts', str(self.state_dir))
                / f'{ct.TID}.facts')
        if not path.exists():
            return None
        return dict(line.split('=', 1)
                    for line in path.read_text().splitlines())


def _run(h, script):
    for _label, op in script:
        op(h)


class FlagOn(unittest.TestCase):

    def test_auto_simple_records_spawns_facts_and_the_gate(self):
        name = 'auto-simple'
        complexity, script = ct.scenarios()[name]
        with FactsHarness(complexity) as h:
            self.assertIsNotNone(h.rec)
            files_seen = []
            real_preamble = sup_mod._preamble_mod.run_preamble

            def _preamble(tid, **kw):
                files_seen.append(h.facts_file())
                return real_preamble(tid, **kw)

            with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                                   _preamble):
                _run(h, script[:5])
            # D7: the facts file existed before the first preamble.
            self.assertEqual(files_seen[0]['CONTROL_FACTS_V'], '1')
            records = h.records()
            spawns = [r for r in records if r['kind'] == 'policy'
                      and r['type'] == 'phase-spawn']
            self.assertGreaterEqual(len(spawns), 2)
            self.assertEqual(spawns[0]['position'], 'STEP_1')
            self.assertEqual(len({(r['position'], r['generation'])
                                  for r in spawns}), len(spawns))
            plans = [r for r in records if r['kind'] == 'policy'
                     and r['type'] == 'plan-approval']
            self.assertEqual([p['rule'] for p in plans], ['entry-gate'])
            facts = h.rec.facts_of(ct.TID)
            self.assertEqual((facts['mode'], facts['class']),
                             ('auto', 'simple'))
            now = h.facts_file()
            self.assertEqual((now['CONTROL_MODE'], now['CONTROL_CLASS'],
                              now['CONTROL_APPROVAL']),
                             ('auto', 'simple', 'policy'))
            # Workers are told where the facts are.
            env = sup_mod._build_worker_env(
                ['claude'], ct.TID, 3, str(h.state_dir), str(h.state_dir),
                'run', 'implement', {})
            self.assertEqual(env.get('FLEET_CONTROL_FACTS_DIR'),
                             str(control_state.path('facts',
                                                    str(h.state_dir))))
            _run(h, script[5:])
            # Done: the terminal note, the file removed.
            topics = [r.get('topic') for r in h.records()
                      if r['kind'] == 'note']
            self.assertIn('ticket-terminal', topics)
            self.assertIsNone(h.facts_file())
            h.sup._facts_health()
            health = h.sup._health_state['control_facts']
            self.assertTrue(health['enabled'])
            self.assertEqual(health['ledger']['state'], 'ok')
            status = json.loads(control_state.path(
                'facts-status', str(h.state_dir)).read_text())
            self.assertEqual(status['pid'], os.getpid())

    def test_slice_4b_release_runs_at_boundaries_and_reaps_are_marked(self):
        # The release step runs on the main thread before a step is
        # dispatched (and so before any bash gate reads the facts file);
        # every reap stores its ledger seq as a `reap-mark` note and hands
        # the worker's pid as its process group.
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            calls, reaps = [], []
            real_release, real_reaped = h.rec.release, h.rec.reaped

            def release(tid=None):
                calls.append(tid)
                return real_release(tid)

            def reaped(tid, position, generation, obs, pgid=None):
                reaps.append(pgid)
                return real_reaped(tid, position, generation, obs, pgid=pgid)

            with mock.patch.object(h.rec, 'release', release), \
                    mock.patch.object(h.rec, 'reaped', reaped):
                _run(h, script)
            self.assertIn(ct.TID, calls)
            self.assertTrue(reaps)
            self.assertTrue(all(isinstance(p, int) for p in reaps), reaps)
            marks = [r for r in h.records() if r['kind'] == 'note'
                     and r.get('topic') == 'reap-mark']
            self.assertEqual(len(marks), len(reaps))
            self.assertEqual(h.rec.health()['release_errors'], 0)

    def test_an_aux_reap_moves_the_bracket(self):
        # Review of #1002: an inspector or prescan worker brackets like a
        # phase worker (reap-mark, process group), without facts.
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            _run(h, script[:3])
            before = len([r for r in h.records() if r['kind'] == 'note'
                          and r.get('topic') == 'reap-mark'])
            h.sup._facts_bracket_open(ct.TID)
            h.sup._facts_aux_reaped(ct.TID, {'pid': 990777,
                                             'generation': 9, 'aux': {}})
            h.drain()
            marks = [r for r in h.records() if r['kind'] == 'note'
                     and r.get('topic') == 'reap-mark']
            self.assertEqual(len(marks), before + 1)
            self.assertEqual(h.rec._pgid[ct.TID], 990777)

    def test_a_killed_worker_closes_its_bracket(self):
        # S2 of the review of #1002: a kill does the reap bookkeeping.
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            _run(h, script[:3])
            before = len([r for r in h.records() if r['kind'] == 'note'
                          and r.get('topic') == 'reap-mark'])
            h.sup._facts_killed(ct.TID, {'pid': 990888, 'generation': 9,
                                         'phase': 'implement', 'aux': None,
                                         'log_file': '', 'step_id': 'STEP_4',
                                         'log_line_offset': 0})
            h.drain()
            marks = [r for r in h.records() if r['kind'] == 'note'
                     and r.get('topic') == 'reap-mark']
            self.assertEqual(len(marks), before + 1)
            self.assertEqual(h.rec._pgid[ct.TID], 990888)
            # Flag off: nothing.
            h.sup._facts, saved = None, h.sup._facts
            h.sup._facts_killed(ct.TID, {'pid': 1, 'phase': 'x'})
            h.sup._facts = saved

    def test_a_fork_that_raises_closes_the_prepared_bracket(self):
        # Round 2 of the slice 4b review, nit: `spawn_phase` prepares
        # before the fork; a fork that raises calls `spawn_failed`.
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            _run(h, script[:3])
            calls = []
            real = h.rec.spawn_failed
            h.rec.spawn_failed = lambda tid: (calls.append(tid), real(tid))

            def boom(*_a, **_kw):
                raise sup_mod.SpawnError('no fork')
            with mock.patch.object(sup_mod, 'spawn_phase_worker', boom):
                with self.assertRaises(sup_mod.SpawnError):
                    h.sup.spawn_phase(ct.TID, 'STEP_4', '/dev/null')
            self.assertEqual(calls, [ct.TID])
            self.assertNotIn(ct.TID, h.rec._opened)
            # Flag off: nothing to close.
            h.sup._facts, saved = None, h.sup._facts
            h.sup._facts_spawn_failed(ct.TID)
            h.sup._facts = saved

    def test_a_ledger_fault_never_stops_a_spawn(self):
        # D4: the ledger directory is a file; every spawn still happens.
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            ledger = control_state.path('ledger', str(h.state_dir))
            ledger.write_text('not a directory\n')
            os.environ['FLEET_CONTROL_FACTS'] = 'true'
            h.sup._control_facts = True
            h.rec = h.sup.control_facts_start(threaded=False)
            notices = []
            with mock.patch.object(h.sup, '_notify_control',
                                   lambda t, x: notices.append(x)):
                _run(h, script)
            self.assertEqual(h.rec.state, 'fault')
            self.assertEqual(len(notices), 1)
            self.assertGreaterEqual(h.rec.health()['pending'], 1)


class GateBeforeTheFirstRead(unittest.TestCase):
    """MUST-FIX 1 (round 2): an auto ticket that reaches the entry gate
    before the recorder's first ledger read is not held for a person: no
    hold row, no announce or notice, no reconcile spawn; the gate passes on
    a later cycle once the ledger is read."""

    QUIET = ('announce_gate_hold', 'notify_gate_held', 'notify_gate_stop')

    def _assert_quiet(self, h):
        self.assertFalse(sup_mod._store_ticket_is_held(h.state_dir, ct.TID))
        for event in h.events:
            for key in self.QUIET:
                self.assertNotIn(key, event)
            self.assertNotEqual(event.get('spawn'), 'STEP_3_5')

    def _cycle(self, h):
        """One later cycle's reap pass with no worker exiting."""
        with mock.patch.object(h.sup._reaper, 'reap', return_value=[]):
            with h.sup._state_lock:
                h.sup._reap_children_locked()
        h.sup._drain_offlock()

    def _spawned(self, h):
        return [e['spawn'] for e in h.events if 'spawn' in e]

    def test_a_reap_before_the_read_waits_then_passes(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            _run(h, script[:4])        # seed, dispatch, appraise, gate rc
            spawned = len(self._spawned(h))
            # The ledger not read yet (a fleetd that just started).
            h.rec._loaded_once = False
            self.assertTrue(h.sup._facts_loading())
            drain = h.drain
            h.drain = lambda: None
            script[4][1](h)            # exec reaped
            self.assertIn(ct.TID, h.sup._facts_wait_reaps)
            self.assertEqual(len(self._spawned(h)), spawned)
            self._cycle(h)             # still not read: still waiting
            self.assertIn(ct.TID, h.sup._facts_wait_reaps)
            self.assertEqual(len(self._spawned(h)), spawned)
            self._assert_quiet(h)
            # The read ends; the next cycle advances, the gate passes.
            h.rec._loaded_once = True
            h.drain = drain
            self._cycle(h)
            h.drain()
            self.assertEqual(h.sup._facts_wait_reaps, {})
            self.assertGreater(len(self._spawned(h)), spawned)
            self._assert_quiet(h)
            self.assertEqual(h.facts_file()['CONTROL_APPROVAL'], 'policy')

    def test_a_gate_answering_hold_runs_again_silently(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            _run(h, script[:3])        # seed, dispatch, appraise
            h.gate(0, 0)               # the gate runs twice
            spawned = len(self._spawned(h))
            real = h.sup._facts_gate
            with mock.patch.object(
                    h.sup, '_facts_gate',
                    lambda tid, rule, *a, **k: 'hold'
                    if rule == 'entry-gate' else real(tid, rule, *a, **k)):
                script[4][1](h)        # exec reaped, the gate says hold
                self.assertIn(ct.TID, h.sup._facts_gate_retry)
                self.assertEqual(len(self._spawned(h)), spawned)
                self._assert_quiet(h)
            self._cycle(h)             # fleetd's own answer now: runs again
            h.drain()
            self.assertEqual(h.sup._facts_gate_retry, {})
            self.assertGreater(len(self._spawned(h)), spawned)
            self._assert_quiet(h)


class WaitingForTheRead(unittest.TestCase):
    """Round 3: what waits for the first ledger read is re-checked before
    it goes on (S3), holds a version-drain exit (S2), shows on /health
    (S1), and a queued first dispatch on the real loading recorder keeps
    its entry and passes after the load (N1)."""

    def _wait_at_exec(self, h, script):
        _run(h, script[:4])            # seed, dispatch, appraise, gate rc
        h.rec._loaded_once = False
        drain = h.drain
        h.drain = lambda: None
        script[4][1](h)                # exec reaped: waits
        self.assertIn(ct.TID, h.sup._facts_wait_reaps)
        return drain

    def _load_and_cycle(self, h, drain):
        h.rec._loaded_once = True
        h.drain = drain
        with mock.patch.object(h.sup._reaper, 'reap', return_value=[]):
            with h.sup._state_lock:
                h.sup._reap_children_locked()
        h.sup._drain_offlock()

    def _spawned(self, h):
        return [e['spawn'] for e in h.events if 'spawn' in e]

    def test_a_stop_or_cancel_during_the_wait_drops_it(self):
        gh = sup_mod._gate_hold_mod
        real_read = gh._read_ticket_manifest
        for how in ('stop', 'cancel', 'terminal'):
            with self.subTest(how=how):
                complexity, script = ct.scenarios()['auto-simple']
                with FactsHarness(complexity) as h:
                    drain = self._wait_at_exec(h, script)
                    spawned = len(self._spawned(h))
                    patches = []
                    if how == 'stop':
                        patches.append(mock.patch.object(
                            sup_mod, '_collect_stop_pinned_tids',
                            lambda sd: {ct.TID}))
                    elif how == 'cancel':
                        patches.append(mock.patch.object(
                            gh, '_read_ticket_manifest',
                            lambda tid, **kw: {'stage': 'Canceled'}
                            if tid == ct.TID else real_read(tid, **kw)))
                    else:
                        patches.append(mock.patch.object(
                            sup_mod, '_log_reached_terminal',
                            lambda sd, tid: tid == ct.TID))
                    with patches[0]:
                        self._load_and_cycle(h, drain)
                    self.assertEqual(h.sup._facts_wait_reaps, {})
                    self.assertEqual(len(self._spawned(h)), spawned)
                    self.assertIsNone(h.sup._children.get(ct.TID))

    def test_a_waiting_reap_holds_a_version_exit_and_shows_on_health(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            drain = self._wait_at_exec(h, script)
            self.assertIn('wait for the control-facts ledger',
                          h.sup._version_exit_blocker())
            self.assertFalse(h.sup._version_drain)
            h.sup._facts_health()
            block = h.sup._health_state['control_facts']
            self.assertEqual(block['waiting_reaps'], [ct.TID])
            self.assertEqual(block['gate_retries'], [])
            self._load_and_cycle(h, drain)
            h.sup._facts_health()
            self.assertEqual(
                h.sup._health_state['control_facts']['waiting_reaps'], [])

    def test_a_queued_first_dispatch_at_the_gate_on_the_loading_recorder(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            script[0][1](h)            # seed
            sup_mod._store_record_position(str(h.state_dir), ct.TID,
                                           'STEP_2_5', source='dispatch')
            h.gate(0, 0)
            # The real recorder, never read yet (no drain before this).
            self.assertTrue(h.rec.loading())
            qfile = (h.state_dir
                     / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
            qfile.write_text(json.dumps({'tid': ct.TID, 'reason': 'dispatched',
                                         'queued_at': ct.TS}) + '\n')
            with h.sup._state_lock:
                h.sup._consume_queue_locked()
            h.sup._drain_offlock()
            # Kept its entry, took no slot, nothing held or said.
            self.assertIn(ct.TID, qfile.read_text())
            self.assertIsNone(h.sup._children.get(ct.TID))
            self.assertFalse(sup_mod._store_ticket_is_held(h.state_dir,
                                                           ct.TID))
            self.assertEqual(self._spawned(h), [])
            quiet = ('announce_gate_hold', 'notify_gate_held',
                     'notify_gate_stop')
            self.assertFalse([e for e in h.events
                              if any(k in e for k in quiet)])
            # The read; the next queue pass passes the gate.
            h.drain()
            self.assertFalse(h.rec.loading())
            with h.sup._state_lock:
                h.sup._consume_queue_locked()
            h.sup._drain_offlock()
            h.drain()
            self.assertFalse(qfile.exists()
                             and ct.TID in qfile.read_text())
            self.assertTrue(self._spawned(h))
            self.assertFalse([e for e in h.events
                              if any(k in e for k in quiet)])
            self.assertEqual(h.facts_file()['CONTROL_APPROVAL'], 'policy')


class Restarts(unittest.TestCase):

    def test_an_adopted_worker_reaped_gets_its_late_spawn_record(self):
        # S1: a worker started by the fleetd before this one, adopted at
        # start, exits; its spawn record never got written.
        complexity, _script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            sup_mod._store_record_position(str(h.state_dir), ct.TID,
                                           'STEP_4', source='dispatch')
            h.sup._children.add(tid=ct.TID, pid=2 ** 22 + 12345,
                                generation=5, reason='dispatched',
                                adopted=True)
            h.sup.poll_adopted_workers()
            h.drain()
            spawns = [r for r in h.records() if r['kind'] == 'policy'
                      and r['type'] == 'phase-spawn']
            self.assertEqual([(r['position'], r['generation'],
                               r['ext'].get('late')) for r in spawns],
                             [('STEP_4', 5, True)])

    def test_a_failed_start_leaves_nothing_behind(self):
        # S5: the recorder is built, then its start fails.
        complexity, _script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            h.sup._control_facts = True
            from fleetd import facts as facts_mod
            with mock.patch.object(facts_mod.Recorder, 'start',
                                   side_effect=RuntimeError('boom')):
                self.assertIsNone(h.sup.control_facts_start(threaded=False))
            self.assertIsNone(h.sup._facts)
            self.assertIsNone(sup_mod._CONTROL_FACTS_DIR)
            self.assertNotIn('FLEET_CONTROL_FACTS_DIR', os.environ)

    def test_a_rule_mismatch_notice_is_posted_from_the_main_thread(self):
        # S9: the recorder queues it; the main loop posts it, outside the
        # lock, and the health refresh does not.
        complexity, _script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            h.rec._notices.append((ct.TID, 'text'))
            posted = []
            with mock.patch.object(h.sup, '_notify_control',
                                   lambda t, x: posted.append((t, x))):
                h.sup._facts_health()
                self.assertEqual(posted, [])
                h.sup.control_facts_notices()
            self.assertEqual(posted, [(ct.TID, 'text')])


class FlagOff(unittest.TestCase):

    def test_nothing_is_recorded_and_no_name_is_set(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            self.assertIsNone(h.rec)
            self.assertIsNone(h.sup._facts)
            _run(h, script)
            for kind in ('ledger', 'ledger-pending', 'facts',
                         'facts-status'):
                self.assertFalse(control_state.path(
                    kind, str(h.state_dir)).exists(), kind)
            self.assertNotIn('control_facts', h.sup._health_state)
            self.assertIsNone(sup_mod._CONTROL_FACTS_DIR)
            self.assertNotIn('FLEET_CONTROL_FACTS_DIR', os.environ)
            env = sup_mod._build_worker_env(
                ['claude'], ct.TID, 3, str(h.state_dir), str(h.state_dir),
                'run', 'implement', {})
            self.assertNotIn('FLEET_CONTROL_FACTS_DIR', env)


class OnOffOn(unittest.TestCase):
    """F13 (design "New tests for the catalogue"): "Flag on with a ticket at
    `STEP_4`; flag on, off, on → baseline notes; no contradiction"; D3a:
    "flag on, off, on again with a plan change in between, no
    contradiction".

    The real supervisor runs the ticket with the flag on, then with it off
    (the recorder stopped and every control piece dropped: the shape of a
    fleetd started with the flag off, `_facts_hold_off`), then on again.
    The off and on switches are made in one process so the live worker
    stays in the child table, as an adopted worker would after a restart."""

    def _off(self, h):
        h.sup.control_facts_stop()
        h.sup._facts = None
        h.sup._facts_hold_off()
        h.sup._control_facts = False
        sup_mod._CONTROL_FACTS_DIR = None
        os.environ.pop(sup_mod.CONTROL_FACTS_DIR_SETTING, None)
        os.environ['FLEET_CONTROL_FACTS'] = 'false'
        h.rec = None

    def _on(self, h):
        os.environ['FLEET_CONTROL_FACTS'] = 'true'
        h.sup._control_facts = True
        h.rec = h.sup.control_facts_start(threaded=False)
        self.assertIsNotNone(h.rec)
        h.drain()

    def _ledger_bytes(self, h):
        root = control_state.path('ledger', str(h.state_dir))
        return {p.name: p.read_bytes() for p in sorted(root.rglob('*'))
                if p.is_file()}

    def _spawned(self, h):
        return [e['spawn'] for e in h.events if 'spawn' in e]

    def _on_off_on(self, h, script):
        """Flag on through the entry gate, flag off for two phases (the plan
        changes and a Rough outcome label is written), flag on again with
        a worker live. Returns the ticket-fact notes of the first period."""
        _run(h, script[:5])
        self.assertIsNotNone(h.sup._children.get(ct.TID))
        first = [r for r in h.records() if r['kind'] == 'note'
                 and r.get('topic') == 'ticket-fact']
        self.assertTrue(first)
        before = self._ledger_bytes(h)
        self._off(h)
        spawned = len(self._spawned(h))
        _run(h, script[5:7])
        self.assertGreater(len(self._spawned(h)), spawned)
        (h.ticket_dir / 'simple-fix.md').write_text(
            '# Simple fix\n\nChanged while the flag was off.\n')
        h.add('META|autonomy|info|auto', 'META|outcome-label|info|Rough')
        # Flag off: nothing written, nothing loaded.
        self.assertEqual(self._ledger_bytes(h), before,
                         'flag off wrote to the ledger')
        self.assertIsNone(h.sup._facts)
        self.assertIsNone(h.sup._control_holds)
        self.assertIsNotNone(h.sup._children.get(ct.TID))
        self._on(h)
        return first

    def test_f13_flag_on_off_on_no_contradiction_and_no_pause(self):
        """F13: "flag on, off, on → ...; no contradiction"."""
        from fleetd import control_hold as hm
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            self._on_off_on(h, script)
            facts = h.rec.facts_of(ct.TID)
            self.assertEqual((facts['mode'], facts['class']),
                             ('auto', 'simple'))
            # Nothing that happened while the flag was off is a
            # contradiction, now or for the rest of the run, and nothing
            # pauses: the ticket runs to its terminal.
            spawned = len(self._spawned(h))
            _run(h, script[7:])
            self.assertGreater(len(self._spawned(h)), spawned)
            self.assertEqual([r for r in h.records() if r['kind'] == 'note'
                              and r.get('topic') in (hm.TOPIC_NOTE,
                                                     hm.TOPIC_SUMMARY)],
                             [])
            self.assertFalse(h.sup._control_holds.is_held(ct.TID))
            self.assertFalse(sup_mod._store_ticket_is_held(h.state_dir,
                                                           ct.TID))
            topics = [r.get('topic') for r in h.records()
                      if r['kind'] == 'note']
            self.assertIn('ticket-terminal', topics)

    @unittest.expectedFailure
    def test_f13_flag_on_off_on_takes_a_baseline_under_phase_dispatch(self):
        """F13: "flag on, off, on → baseline notes". Expected failure: every
        phase spawn gets the same generation (`_resolve_generation` reads
        `{tid}-run.json`, phase workers write `{tid}-<phase>-run.json`), so
        D3a's start gap (generation past the last phase-spawn by more than
        one) never fires and the off period is not baselined."""
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            first = self._on_off_on(h, script)
            notes = [r['ext'] for r in h.records() if r['kind'] == 'note'
                     and r.get('topic') == 'ticket-fact'][len(first):]
            self.assertIn(('outcome', 'baseline'),
                          [(n['fact'], n['source']) for n in notes], notes)
            self.assertIn('Rough', h.rec.facts_of(ct.TID)['outcomes'])


class _MergePollInheritingHarness(FactsHarness):
    """A harness whose fleetd inherits stale merge-poll control names."""

    def _env(self):
        super()._env()
        os.environ['MERGE_POLL_CONTROL_FILE'] = '/nonexistent/obs.jsonl'
        os.environ['MERGE_POLL_CONTROL_PRS'] = 'TST-1:o/app:12'


class InheritedMergePollNames(unittest.TestCase):
    """Slice 5 review M4: `MERGE_POLL_CONTROL_FILE` and
    `MERGE_POLL_CONTROL_PRS` fleetd inherited (a service unit, a shell) are
    dropped at start, with the flag off or on: no helper and no worker sees
    a stale control set. fleetd's own merge-poll helper still gets the
    values it builds (`_merge_poll_control_env`)."""

    NAMES = ('MERGE_POLL_CONTROL_FILE', 'MERGE_POLL_CONTROL_PRS',
             'MERGE_POLL_CONTROL_GIVEN_UP')

    def test_both_flag_states_drop_the_names(self):
        from fleetd import helper
        for name in self.NAMES:
            self.addCleanup(os.environ.pop, name, None)
        complexity = ct.scenarios()['auto-simple'][0]
        for flag in (False, True):
            with self.subTest(flag=flag), \
                    _MergePollInheritingHarness(complexity, flag=flag) as h:
                for name in self.NAMES:
                    self.assertNotIn(name, os.environ)
                    self.assertNotIn(name, helper.environ_with({}))
                env = sup_mod._build_worker_env(
                    ['claude'], ct.TID, 3, str(h.state_dir),
                    str(h.state_dir), 'run', 'implement', {})
                for name in self.NAMES:
                    self.assertNotIn(name, env)
                if flag:
                    built = h.sup._merge_poll_control_env(
                        h.state_dir / 'runs.jsonl')
                    self.assertEqual(sorted(built), sorted(self.NAMES))
                    self.assertEqual(built['MERGE_POLL_CONTROL_PRS'], '')
                    self.assertEqual(
                        built['MERGE_POLL_CONTROL_GIVEN_UP'], '')


if __name__ == '__main__':
    unittest.main()
