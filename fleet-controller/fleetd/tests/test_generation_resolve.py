"""F13 (fleet 0.115.5): each phase spawn of a ticket takes the next
generation.

`Supervisor._resolve_generation` reads the ticket-level `{tid}-run.json`
and, under phase dispatch, every `{tid}-{phase}-run.json` whose own `tid` is
the ticket. `_write_last_generation` keeps the highest generation, so a
restart that deletes the phase files one by one keeps the sequence. An
inspector or prescan worker runs at the ticket's current generation
(`_current_generation`): it records no `phase-spawn`, so it must not open a
gap that control facts would read as an unwatched period.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_generation_resolve.py -v
"""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd.tests import _cycle_trace as ct  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests.test_facts_supervisor import FactsHarness  # noqa: E402

# A pid no process holds (above the default pid_max of 4194304).
DEAD_PID = 2 ** 22 + 4242


def _old_resolve(state_dir, tid):
    """`_resolve_generation` as it was before 0.115.5: fence, the
    ticket-level run record, the last-generation record."""
    prior = 0
    for name, key in ((f'{tid}-fence', 'fenced_generation'),
                      (f'{tid}-run.json', 'generation'),
                      (f'{tid}-last-generation', 'generation')):
        path = Path(state_dir) / name
        if path.is_file():
            prior = max(prior, json.loads(path.read_text()).get(key, 0))
    return prior + 1


def _run_file(state_dir, tid, generation, phase='', pid=DEAD_PID):
    sup_mod._write_run_registry(str(state_dir), tid, pid, generation,
                                phase=phase)


def _spawns(h):
    return [(e['spawn'], e['generation']) for e in h.events if 'spawn' in e]


class _StateDir(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='fleetd-gen-')
        self.addCleanup(self._tmp.cleanup)
        self.state = Path(self._tmp.name)
        patch = mock.patch.dict(os.environ,
                                {'FLEET_STORE_ENABLE': 'false'})
        patch.start()
        self.addCleanup(patch.stop)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 'x.pid'),
            spawn_enabled=False)


class Resolve(_StateDir):

    def test_consecutive_phase_spawns_advance(self):
        tid = 'T-1'
        self.assertEqual(self.sup._resolve_generation(tid), 1)
        for gen, phase in enumerate(('APPRAISE', 'EXEC', 'IMPLEMENT',
                                     'VERIFY', 'IMPLEMENT'), start=1):
            self.assertEqual(self.sup._resolve_generation(tid), gen)
            _run_file(self.state, tid, gen, phase)
        # The second IMPLEMENT overwrote the first's file: still highest.
        self.assertEqual(self.sup._resolve_generation(tid), 6)

    def test_prefix_ids_are_isolated(self):
        _run_file(self.state, 'A-10', 7, 'IMPLEMENT')
        _run_file(self.state, 'A-1-2', 9, 'IMPLEMENT')
        _run_file(self.state, 'A-1-2', 11)           # A-1-2-run.json
        _run_file(self.state, 'A-1.x', 13, 'EXEC')
        self.assertEqual(self.sup._resolve_generation('A-1'), 1)
        _run_file(self.state, 'A-1', 2, 'EXEC')
        self.assertEqual(self.sup._resolve_generation('A-1'), 3)
        self.assertEqual(self.sup._resolve_generation('A-10'), 8)
        self.assertEqual(self.sup._resolve_generation('A-1-2'), 12)

    def test_a_phase_file_naming_another_ticket_is_not_read(self):
        path = self.state / 'A-1-exec-run.json'
        path.write_text(json.dumps({'tid': 'A-1-exec', 'generation': 40}))
        bad = self.state / 'A-1-verify-run.json'
        bad.write_text('[1, 2]')
        self.assertEqual(self.sup._resolve_generation('A-1'), 1)

    def test_legacy_path_is_unchanged(self):
        # Ticket-level shapes only: the new resolver answers as the old one.
        cases = [
            {},
            {'run': 4},
            {'run': 4, 'fence': 6},
            {'last': 9, 'run': 2},
            {'fence': 3, 'last': 3},
        ]
        for case in cases:
            with self.subTest(case=case):
                tid = f"L-{len(list(self.state.iterdir()))}"
                if 'run' in case:
                    _run_file(self.state, tid, case['run'])
                if 'fence' in case:
                    (self.state / f'{tid}-fence').write_text(json.dumps(
                        {'tid': tid, 'fenced_generation': case['fence']}))
                if 'last' in case:
                    sup_mod._write_last_generation(self.state, tid,
                                                   case['last'])
                self.assertEqual(self.sup._resolve_generation(tid),
                                 _old_resolve(self.state, tid))

    def test_a_fence_still_raises_the_next_generation(self):
        tid = 'F-1'
        _run_file(self.state, tid, 3, 'IMPLEMENT')
        (self.state / f'{tid}-fence').write_text(json.dumps(
            {'tid': tid, 'fenced_generation': 3}))
        self.assertEqual(self.sup._resolve_generation(tid), 4)


class ReapAndRestart(_StateDir):

    def test_scan_registry_keeps_the_highest_generation(self):
        tid = 'R-1'
        # Name order (exec, implement, verify) is not spawn order.
        _run_file(self.state, tid, 5, 'EXEC')
        _run_file(self.state, tid, 3, 'IMPLEMENT')
        _run_file(self.state, tid, 2, 'VERIFY')
        self.assertEqual(sup_mod.scan_registry(self.state), [])
        self.assertEqual(list(self.state.glob('*-run.json')), [])
        self.assertEqual(json.loads(
            (self.state / f'{tid}-last-generation').read_text()),
            {'generation': 5})
        restarted = sup_mod.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 'y.pid'),
            spawn_enabled=False)
        self.assertEqual(restarted._resolve_generation(tid), 6)

    def test_last_generation_is_never_lowered(self):
        sup_mod._write_last_generation(self.state, 'R-2', 7)
        sup_mod._write_last_generation(self.state, 'R-2', 4)
        self.assertEqual(json.loads(
            (self.state / 'R-2-last-generation').read_text()),
            {'generation': 7})
        sup_mod._write_last_generation(self.state, 'R-2', 8)
        self.assertEqual(json.loads(
            (self.state / 'R-2-last-generation').read_text()),
            {'generation': 8})

    def test_an_unreadable_last_generation_is_replaced(self):
        (self.state / 'R-3-last-generation').write_text('not json')
        sup_mod._write_last_generation(self.state, 'R-3', 2)
        self.assertEqual(json.loads(
            (self.state / 'R-3-last-generation').read_text()),
            {'generation': 2})

    def test_phase_files_survive_a_reap(self):
        # A reaped phase worker's file stays until the next start's scan,
        # so the next spawn of the same fleetd is one higher.
        tid = 'R-4'
        _run_file(self.state, tid, 1, 'APPRAISE')
        _run_file(self.state, tid, 2, 'EXEC')
        self.assertEqual(self.sup._resolve_generation(tid), 3)


class CurrentGeneration(_StateDir):

    def test_aux_runs_at_the_latest_spawn(self):
        tid = 'C-1'
        self.assertEqual(self.sup._current_generation(tid), 1)
        _run_file(self.state, tid, 4, 'IMPLEMENT')
        self.assertEqual(self.sup._current_generation(tid), 4)
        # The aux worker writes its own record at that generation (an
        # inspector under the inspected phase's name): nothing moves.
        _run_file(self.state, tid, 4, 'IMPLEMENT')
        self.assertEqual(self.sup._resolve_generation(tid), 5)

    def test_a_fenced_latest_generation_takes_the_next(self):
        tid = 'C-2'
        _run_file(self.state, tid, 4, 'IMPLEMENT')
        (self.state / f'{tid}-fence').write_text(json.dumps(
            {'tid': tid, 'fenced_generation': 4}))
        self.assertEqual(self.sup._current_generation(tid), 5)
        (self.state / f'{tid}-fence').write_text('torn')
        # An unreadable fence fences everything (flow.sh refuses on it).
        self.assertEqual(self.sup._current_generation(tid),
                         self.sup._resolve_generation(tid))


class _AuxStubs:
    """Inspector after the first IMPLEMENT, prescan before the first
    dispatch: each spawns one aux worker the scenario then reaps."""

    def __init__(self, h):
        self.h = h
        self.instructions = h.root / 'inspector.md'
        self.instructions.write_text('Inspect.\n')
        self.inspected = False
        self.prescanned = False
        self.aux_gens = []

    def inspector(self, phase, tid, log_file, **_kw):
        if phase == 'IMPLEMENT' and not self.inspected:
            self.inspected = True
            return router_step.Inspector(True, 'IMPLEMENT',
                                         str(self.instructions), '')
        return router_step.Inspector(True, 'skip', '', '')

    def prescan_gate(self, *a, **kw):
        if not self.prescanned:
            self.prescanned = True
            return router_step.PrescanGate(True, str(self.h.root), 'app',
                                           'stale', '')
        return router_step.PrescanGate(True, '', '', '', '')


def _aux_script(script):
    """auto-simple with a prescan worker reaped after the dispatch and an
    inspector worker reaped after implement."""
    out = []
    for label, op in script:
        out.append((label, op))
        if label == 'dispatch':
            out.append(('prescan reaped', ct._w()))
        if label == 'implement reaped':
            out.append(('inspector reaped', ct._w()))
    return out


def _run(h, script, aux=None):
    for _label, op in script:
        child = h.sup._children.get(ct.TID)
        if aux is not None and child and child.get('aux'):
            aux.aux_gens.append(child['generation'])
        op(h)


class PhaseDispatchFlagOff(unittest.TestCase):

    def test_each_phase_spawn_takes_the_next_generation(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            _run(h, script)
            gens = [g for _s, g in _spawns(h)]
            self.assertEqual(gens, list(range(1, len(gens) + 1)))
            self.assertGreaterEqual(len(gens), 6)

    def test_aux_workers_take_no_generation(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            aux = _AuxStubs(h)
            with mock.patch.object(router_step, 'inspector', aux.inspector), \
                    mock.patch.object(router_step, 'prescan_gate',
                                      aux.prescan_gate):
                _run(h, _aux_script(script), aux)
            self.assertTrue(aux.inspected and aux.prescanned)
            gens = [g for _s, g in _spawns(h)]
            # The prescan of a new ticket has no generation to share: it
            # takes 1 and the first phase spawn 2. After that each phase
            # spawn is one past the last, the inspector in between.
            self.assertEqual(gens, list(range(2, len(gens) + 2)))
            implement = dict(_spawns(h))['STEP_4']
            self.assertEqual(aux.aux_gens, [1, implement])

    def test_the_running_spawn_keeps_its_files_under_retention(self):
        # Retention (FLEET_WORKER_LOG_RETENTION, default 3) now ages out
        # the files of older spawns of one ticket; never those of the
        # worker that runs, and the exit records of the latest three.
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            for _label, op in script:
                op(h)
                child = h.sup._children.get(ct.TID)
                if child is None:
                    continue
                gen = child['generation']
                slug = f"{ct.TID}-{child['phase'].lower()}"
                self.assertTrue(
                    (h.state_dir / f'{slug}-gen{gen}.json').exists(), gen)
                self.assertTrue(
                    (h.state_dir / f'{slug}-gen{gen}.stderr').exists(), gen)
            last = max(g for _s, g in _spawns(h))
            exits = sorted(int(p.name[len(ct.TID) + 4:-len('-exit.json')])
                           for p in h.state_dir.glob(
                               f'{ct.TID}-gen*-exit.json'))
            keep = sup_mod.FLEET_WORKER_LOG_RETENTION
            self.assertEqual(exits, list(range(last - keep + 1, last + 1)))


class PhaseDispatchFlagOn(unittest.TestCase):

    def _restart_recorder(self, h):
        """A fleetd restart, as far as control facts go: the recorder
        stops and starts again with a worker live (D3a's start)."""
        h.sup.control_facts_stop()
        h.sup._facts = None
        h.sup._facts_hold_off()
        h.rec = h.sup.control_facts_start(threaded=False)
        h.drain()

    def setUp(self):
        # Every start baseline the recorder takes (D3a: no facts, or a
        # generation gap), whether or not it found a stricter value to
        # note; a note is written only then. The first dispatch of a new
        # ticket is a baseline of its own and is not counted here.
        from fleetd import facts as facts_mod
        self.taken = []
        real = facts_mod.Recorder._apply_start

        def _apply_start(rec, tid, intent):
            generation = intent.get('gen')
            last = rec.index.last_spawn_gen.get(tid)
            for job in rec._jobs:
                if job.kind == 'spawn' and job.tid == tid:
                    last = max(last or 0, job.spawn[1])
            if (not rec.index.ticket(tid).has_facts()
                    or (last is not None and generation > last + 1)):
                self.taken.append((tid, generation, last))
            return real(rec, tid, intent)

        patch = mock.patch.object(facts_mod.Recorder, '_apply_start',
                                  _apply_start)
        patch.start()
        self.addCleanup(patch.stop)

    def _baselines(self, h):
        notes = [r['ext'] for r in h.records() if r['kind'] == 'note'
                 and r.get('topic') == 'ticket-fact'
                 and r['ext'].get('source') == 'baseline']
        return notes + self.taken

    def _spawn_gens(self, h):
        return [r['generation'] for r in h.records()
                if r['kind'] == 'policy' and r['type'] == 'phase-spawn']

    def test_no_baseline_across_ordinary_spawns(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            for index, (_label, op) in enumerate(script):
                op(h)
                if index >= 2 and h.sup._children.get(ct.TID):
                    self._restart_recorder(h)
            self.assertEqual(self._baselines(h), [])
            gens = self._spawn_gens(h)
            self.assertEqual(gens, list(range(1, len(gens) + 1)))

    def test_no_baseline_with_inspector_and_prescan_between(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            aux = _AuxStubs(h)
            with mock.patch.object(router_step, 'inspector', aux.inspector), \
                    mock.patch.object(router_step, 'prescan_gate',
                                      aux.prescan_gate):
                for _label, op in _aux_script(script):
                    op(h)
                    if h.sup._children.get(ct.TID):
                        self._restart_recorder(h)
            self.assertTrue(aux.inspected and aux.prescanned)
            self.assertEqual(self._baselines(h), [])
            gens = self._spawn_gens(h)
            self.assertEqual(gens, list(range(2, len(gens) + 2)))


class UpgradeHold(unittest.TestCase):
    """A ticket held under the old numbering (every spawn at generation 1,
    hold id `hold:TST-1:g1:a0`) when the new code starts: the hold releases
    through its normal path, is announced once, and the next spawn takes a
    higher generation."""

    def _old_numbering(self):
        return mock.patch.object(
            sup_mod.Supervisor, '_resolve_generation',
            lambda self, tid: _old_resolve(self._state_dir, tid))

    def _check(self, flag):
        complexity, script = ct.scenarios()['semi-auto-hold-release']
        labels = [label for label, _op in script]
        held = labels.index('exec reaped') + 1
        with FactsHarness(complexity, flag=flag) as h:
            if flag:
                # The stub gate releases; with the flag on fleetd also
                # needs the person's approval the real gate would read
                # (as test_control_lines does for this scenario).
                h.rec._manifest = lambda tid: {
                    'stage': 'Ready', 'approved': True,
                    'approval_provenance': 'human'}
            with self._old_numbering():
                _run(h, script[:held])
            ticket = sup_mod._store_get_ticket(str(h.state_dir), ct.TID)
            self.assertEqual(int(ticket['held']), 1)
            self.assertEqual(ticket['hold_id'], f'hold:{ct.TID}:g1:a0')
            self.assertEqual({g for _s, g in _spawns(h)}, {1})
            if not flag:
                # The new code starts: a new supervisor on the same state.
                sup_mod.scan_registry(h.state_dir)
                h.sup = sup_mod.Supervisor(
                    state_dir=str(h.state_dir),
                    pidfile=str(h.state_dir / 'test2.pid'),
                    spawn_enabled=True, max_concurrent=3,
                    claude_bin='claude')
            before = len(_spawns(h))
            _run(h, script[held:])
            ticket = sup_mod._store_get_ticket(str(h.state_dir), ct.TID)
            self.assertEqual(int(ticket['held'] or 0), 0)
            after = _spawns(h)[before:]
            self.assertTrue(after)
            self.assertEqual([g for _s, g in after],
                             list(range(2, 2 + len(after))))
            announced = [e for e in h.events if 'announce_gate_hold' in e]
            self.assertEqual(len(announced), 1, announced)
            self.assertEqual(
                [e for e in h.events if 'notify_gate_held' in e][1:], [])

    def test_flag_off_after_a_restart(self):
        self._check(flag=False)

    def test_flag_on(self):
        self._check(flag=True)


if __name__ == '__main__':
    unittest.main()
