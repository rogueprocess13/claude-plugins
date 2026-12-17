"""One fixed run of everything slice E2c of control-enforcement touched in a
shared function, for the test that a fleetd that is not managed does what it
did before (`test_enforce_approvals.py`,
`fixtures/enforce-approvals-unmanaged.json`). No worker, no network. To
record it again, run this file with the base version's `fleet-controller`
folder as its argument (its `ticket-auto-pipeline` beside it).
"""

import io
import itertools
import json
import re
import sys
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

PERSON = {'id': 'someone', 'team': None}
APPROVALS = (None, 'policy', 'human')


def _told(h):
    return [list(notice) for notice in h.rec.take_notices()]


def _recorded(h, seen):
    """What the ledger got since `seen`, and the facts file."""
    records = h.records()[seen:]
    return [[[r['kind'], r.get('type') or r.get('topic'), r.get('rule'),
              r.get('position'), r.get('answer'),
              {k: v for k, v in (r.get('ext') or {}).items()
               if k not in ('at', 'blobs', 'plan_id')}] for r in records],
            {k: v for k, v in (h.facts_file() or {}).items()
             if k.startswith(('CONTROL_APPROVAL', 'CONTROL_CLASS',
                              'CONTROL_MODE', 'CONTROL_FACTS_REV'))},
            _told(h)]


def _gates(harness, deployment):
    """The three callers of `_facts_gate`: the entry gate, the gate after
    PR_ITERATE and the probe of a hold, for every mode, class and approval,
    with a gate that passes or holds."""
    out = []
    for mode, cls, given, code in itertools.product(
            ('auto', 'semi-auto', 'manual'), ('simple', 'complex'),
            APPROVALS, (0, 1)):
        with harness(cls) as h:
            if deployment is not None:
                h.sup._deployment = deployment
            h.drain()
            h.sup._notify_control = lambda *a, **k: True
            h.rec._manifest = lambda tid: {
                'stage': 'Ready', 'approved': given is not None,
                'approval_provenance': given}
            h.add(f'META|autonomy|info|{mode}',
                  f'META|complexity|info|{cls}')
            for caller in ('entry', 'reapprove', 'probe'):
                seen = len(h.records())
                h.gate(code)
                h.events = []
                with h.sup._state_lock:
                    if caller == 'entry':
                        h.sup._dispatch_step_locked(
                            'TST-1', 'STEP_3', h.table, str(h.log), '',
                            str(h.env_file), 'x')
                    elif caller == 'reapprove':
                        h.sup._children.remove('TST-1')
                        h.sup._advance_phase_dispatch_locked('TST-1', {
                            'step_id': 'PR_ITERATE', 'phase': 'PR-REVIEW',
                            'log_file': str(h.log), 'reason': 'x',
                            'env_file': str(h.env_file), 'generation': 3,
                            'log_line_offset': 0}, 0, 'exit')
                h.sup._drain_offlock()
                if caller == 'probe':
                    h.sup._children.remove('TST-1')
                    h.hold_pass()
                h.drain()
                row = h.sup_mod._store_get_ticket(str(h.state_dir), 'TST-1')
                out.append([mode, cls, given, code, caller, h.events,
                            [row[k] for k in ('position', 'held', 'hold_kind',
                                              'hold_id', 'hold_reason',
                                              'hold_attempts')],
                            _recorded(h, seen)])
                h.sup_mod._store_clear_holds(str(h.state_dir), ['TST-1'])
    return out


def _approval_kept(harness):
    """An approval the manifest loses, a plan that changes between two
    steps, and a person's rejection, at the terminal."""
    from fleetd import content_id as cid
    from fleetd import decisions as dc
    out = []
    with harness('simple') as h:
        h.drain()
        h.sup._notify_control = lambda *a, **k: True
        manifest = {'stage': 'Ready', 'approved': True,
                    'approval_provenance': 'policy'}
        h.rec._manifest = lambda tid: manifest
        h.add('META|autonomy|info|auto', 'META|complexity|info|simple')
        h.gate(0)
        with h.sup._state_lock:
            h.sup._dispatch_step_locked('TST-1', 'STEP_3', h.table,
                                        str(h.log), '', str(h.env_file), 'x')
        h.drain()
        out.append(_recorded(h, 0))
        for change in ('plan', 'manifest'):
            seen = len(h.records())
            if change == 'plan':
                (h.ticket_dir / 'simple-fix.md').write_text('# Other\n')
            else:
                manifest = {'stage': 'Ready'}
            h.worker(('IMPLEMENT|implement|done|ok',), 'PASS')
            out.append([h.events, _recorded(h, seen)])
        h.sup._children.remove('TST-1')
        seen = len(h.records())
        for stage in ('Todo', 'Review'):
            got = dc.request_and_decide(
                h.rec.ledger, 'TST-1', 'plan-approval',
                lambda: cid.compute('TST-1', 'plan-approval', 'plan-v1',
                                    h.plan_sources()),
                'q', ['approve', 'reject'], 'reject', PERSON, 'terminal',
                lambda *a: True, ext={'stage': stage})
            out.append(got.code)
            h.rec.release('TST-1')
            h.drain()
            facts = h.rec.facts_of('TST-1')
            out.append([facts['class'], facts['approval'],
                        _recorded(h, seen + 2)])
    return out


def _rules(harness):
    """`record_policy` and `create_request`: what counts as a repeat."""
    from fleetd import content_id as cid
    from fleetd import decisions as dc
    out = []
    with harness('simple') as h:
        h.drain()

        def compute():
            return cid.compute('TST-1', 'plan-approval', 'plan-v1',
                               h.plan_sources())
        for generation, epoch in ((1, 1), (1, 2), (2, 2)):
            got = dc.record_policy(h.rec.ledger, 'TST-1', 'plan-approval',
                                   compute, 'entry-gate',
                                   generation=generation,
                                   ext={'epoch': epoch})
            out.append([got.code, got.duplicate, got.record['ext']['epoch']])
            got = dc.create_request(h.rec.ledger, 'TST-1', 'plan-approval',
                                    compute, 'q', ['approve'],
                                    generation=generation,
                                    ext={'epoch': epoch, 'hold': str(epoch)})
            out.append([got.code, got.duplicate, got.record['ext']['epoch']])
    return out


def _store(store_mod, root):
    """The tables of a new store, and the rows of a few holds."""
    with store_mod.FleetStore(root / 'new.db') as st:
        rows = []
        for kind in ('gate', 'human', 'gate'):
            st.record_position('TST-1', 'STEP_3_5')
            rows.append(st.set_hold('TST-1', kind, f'hold:{kind}', 'why', 3))
            rows.append(st.set_hold('TST-1', kind, 'hold:other'))
            row = st.get_ticket('TST-1')
            rows.append({k: v for k, v in row.items()
                         if not k.endswith('_at')})
            rows.append(st.release_hold('TST-1', f'hold:{kind}'))
        tables = [list(row) for row in st.conn.execute(
            'SELECT type, name, sql FROM sqlite_master ORDER BY type, name')]
        return [rows, tables, st.version()]


def _probes(gate_hold, table, log):
    """`reconcile_hold` for each kind and answer, and its limits."""
    out = []
    log.write_text('')
    for kind, cycle, code in itertools.product(
            ('gate', 'human', 'decision', ''), (0, 3), (0, 1, 2, None)):
        row = {'hold_kind': kind, 'hold_id': 'hold:T-5:g1:a0', 'held_at': '',
               'reconcile_cycle': cycle, 'position': 'STEP_3_5'}
        got = gate_hold.reconcile_hold(
            table, 'T-5', row, str(log), facts_on=True,
            entry_gate=lambda *a, **k: (code, []),
            answer_probe=lambda *a, **k: (code == 0, 'x'))
        out.append([kind, cycle, code, list(got)])
    return out


def trace():
    from fleetd import assurance, facts, gate_hold
    from fleetd import store as store_mod
    from fleetd import supervisor as sup_mod
    from fleetd.tests import _cycle_trace as ct
    from fleetd.tests.test_facts_supervisor import FactsHarness

    class Harness(FactsHarness):
        def plan_sources(self):
            return facts.plan_sources('TST-1', str(self.root))

    Harness.sup_mod = sup_mod
    two_user = assurance.Deployment(assurance.TRUSTED, True, False, {}, '')
    # One second for all: held tickets are listed by when their hold began.
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()), \
            mock.patch.object(store_mod, '_now_iso',
                              lambda: '2026-12-11T00:00:00Z'):
        with Harness('simple') as h:
            extra = [_store(store_mod, h.root),
                     _probes(gate_hold, h.table, h.root / 'x.log')]
            (h.state_dir / 'T-6-pipeline.log').write_text('')
            with mock.patch.object(
                    sup_mod, '_find_unreleased_gate_hold',
                    lambda state, tid: {'data': {'reason': 'complex-ticket'}}
                    if tid == 'T-6' else None):
                h.events = []
                h.sup._gate_hold_intake_pass()
            extra.append([h.events, [
                [row['tid'], row['hold_kind'], row['hold_id'],
                 row['hold_reason'], row['hold_attempts']]
                for row in sup_mod._store_held_tickets(h.state_dir)]])
            root = h.root
        got = {'extra': extra, 'gates': _gates(Harness, None),
               'two-user': _gates(Harness, two_user),
               'kept': _approval_kept(Harness), 'rules': _rules(Harness)}
    text = ct._norm(json.dumps(got, sort_keys=True), root)
    text = re.sub(r'fleetd-cycle-trace-[A-Za-z0-9_]+', '@DIR@', text)
    got = json.loads(re.sub(r'[0-9a-f]{32,}', '@HEX@', text))
    got['two-user'] = ('the same' if got['two-user'] == got['gates']
                       else got['two-user'])
    return got


if __name__ == '__main__':
    sys.path.insert(0, sys.argv[1])
    print(json.dumps(trace(), indent=0, sort_keys=True))
