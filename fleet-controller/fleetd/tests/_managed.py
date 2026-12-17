"""The cycle-trace harness with a managed supervisor (control-enforcement):
a trusted managed deployment, a passing self-check, the recorder in this
thread. A test writes the start record with `begin`, and a policy approval
from before the judge with `approve`.
"""

import json
import os
import sys
import time
import types
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))

from fleetd import assurance as a  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402
from fleetd.tests.test_facts_supervisor import FactsHarness  # noqa: E402

TID = ct.TID
MANAGED = a.Deployment(a.TRUSTED, True, True, {}, '')
BAD = a.Deployment(a.BAD, True, False, {}, 'FILE_WRITABLE')
TWO_USER = a.Deployment(a.TRUSTED, True, False, {}, '')
CLICK = '2026-12-11T00:00:00Z'


def self_check(ok=True):
    return types.SimpleNamespace(
        passed=ok, summary=lambda: 'ok' if ok else 'fail ledger')


class _Backend(ct._Backend):
    """Records each fork, with the spawn records the ledger had then."""

    def start(self, spec):
        self.h.forks.append((spec.kind, self.h.spawn_records()))
        return super().start(spec)


class ManagedHarness(FactsHarness):
    def __init__(self, complexity='simple', deployment=MANAGED, seed=(),
                 recorder=True):
        super().__init__(complexity)
        self.deployment = deployment
        self.seed = seed
        self.recorder = recorder
        self.forks = []

    def _env(self):
        super()._env()
        # A managed deployment has the split layout: fleetd refuses to
        # start without it.
        self.exchange = self.root / 'exchange'
        self.exchange.mkdir()
        os.environ.update(FLEET_CONTROL_STATE_DIR=str(self.state_dir),
                          FLEET_WORKER_EXCHANGE_DIR=str(self.exchange))

    def _patches(self):
        super()._patches()
        self._stack.callback(setattr, sup_mod, '_CONTROL_FACTS_PLACED',
                             False)
        previous = spawn_backend.set_for_test(_Backend(self))
        self._stack.callback(spawn_backend.set_for_test, previous)
        real, h = sup_mod.Supervisor.control_facts_start, self

        def start(sup, threaded=True):
            sup._deployment = h.deployment
            sup._self_check = self_check()
            return real(sup, threaded) if h.recorder else None
        self._stack.enter_context(mock.patch.object(
            sup_mod.Supervisor, 'control_facts_start', start))

    def __enter__(self):
        super().__enter__()
        # Each queue pass is far past the longest back-off.
        self.clock = [time.time()]
        self.sup._spawn_holds._now = lambda: self.clock[0]
        self.add('META|autonomy|info|auto', 'META|complexity|info|simple',
                 *self.seed)
        self.drain()
        return self

    # ── what later slices write ────────────────────────────────────────────

    def begin(self, epoch=1, click=CLICK):
        code = self.rec.record_start(TID, epoch, click, 1, 0)
        assert code == '', code

    def observe(self):
        """The mode and the class of the log are facts now, as after the
        ticket's preamble."""
        self.sup._facts_first_dispatch(TID, {}, str(self.log))
        self.drain()

    def approve(self, answer='allow'):
        plan = self.rec._plan_snapshot(TID)
        got = dc.record_policy(
            self.rec.ledger, TID, 'plan-approval', lambda: plan,
            'entry-gate', answer=answer,
            ext={'epoch': self.rec.epoch_of(TID)})
        assert got.ok, got

    def verified(self, *pairs):
        """fleetd verified these pull requests of the run."""
        with self.rec._lock:
            facts = self.rec.index.tickets[TID]
            for pair in pairs:
                facts.prs_seen.append(pair)
                facts.prs_verified.append(pair)
            return facts.since

    def merge_seen(self, pair=('acme/web', 12)):
        """The pull request of the run is merged, by the file of the merge
        poll."""
        since = self.verified(pair)
        path = Path(control_state.path('merge-observations',
                                       self.sup._state_dir))
        path.parent.mkdir(parents=True, exist_ok=True)
        with open(path, 'a') as fh:
            fh.write(json.dumps({
                'kind': 'merge', 'tid': TID, 'repo': pair[0], 'pr': pair[1],
                'state': 'merged', 'observed_at': since}) + '\n')

    # ── reading ────────────────────────────────────────────────────────────

    def spawn_records(self, late=None):
        """[(position, generation)] of the `phase-spawn` records."""
        if self.rec is None:
            return []
        try:
            found = self.records()
        except AssertionError:
            return []
        return [(r['content']['position'], r['generation']) for r in found
                if r.get('type') == 'phase-spawn'
                and (late is None
                     or bool((r.get('ext') or {}).get('late')) is late)]

    def waits(self):
        """The code the ticket waits with, or ''."""
        row = self.sup._spawn_holds._rows.get(TID) or {}
        return row.get('code', '')

    def hold(self):
        """The ticket's store row when it is held, else None."""
        row = sup_mod._store_get_ticket(str(self.state_dir), TID) or {}
        return row if row.get('held') else None

    def position(self):
        return (sup_mod._store_get_position(str(self.state_dir), TID)
                or {}).get('position', '')

    def queued(self):
        return [e['reason'] for e in
                sup_mod._read_queue_entries(self.state_dir)]

    def passes(self, n=1):
        for _ in range(n):
            self.clock[0] += 1000
            self.sup._ledger_passes()
            self.sup._drain_offlock()
            self.sup._spawn_hold_pass()
            self.drain()
