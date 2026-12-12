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
    recorder."""

    def __init__(self, complexity, flag=True):
        super().__init__(complexity)
        self.flag = flag

    def _env(self):
        super()._env()
        if self.flag:
            os.environ['FLEET_CONTROL_FACTS'] = 'true'

    def __enter__(self):
        super().__enter__()
        # No ledger on the main loop in production; here the recorder runs
        # in this thread so a test can read what each boundary recorded.
        self._stack.callback(self._clear_dir)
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
        super().queue(*a, **kw)
        self.drain()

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


if __name__ == '__main__':
    unittest.main()
