"""One fixed run of everything slice E2b of control-enforcement touched in a
shared function, for the test that a fleetd that is not managed does what it
did before (`test_enforce_start.py`, `fixtures/enforce-start-unmanaged.json`).
No worker, no network. To record it again, run this file with the base
version's `fleet-controller` folder as its argument (its
`ticket-auto-pipeline` beside it).
"""

import io
import json
import random
import re
import sys
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

HOLD = json.dumps({'parse_status': 'ok', 'reason': 'x', 'blocks': 'STEP_4',
                   'questions': [{'id': 'Q1', 'text': 'which?'}]})
#: Every loop pattern, and what resets or hides one.
LINES = ('VERIFY|verify|waiting|', 'VERIFY|verify|fail|red',
         'VERIFY|verify|fail|zombie-detected: x', 'VERIFY|verify|done|',
         'IMPLEMENT|implement|waiting|', 'IMPLEMENT|implement|done|',
         'META|gate-stop|fail|VERIFY_ENV_BLOCKED: x',
         'GATE|reconcile|done|cycle#1|held: x', 'GATE|reconcile|done|cycle#2',
         'PR-REVIEW|pr-review|done|WARN', 'PR-REVIEW|pr-review|fail|x',
         'PR-REVIEW|pr-reconcile|done|cycle#1')


def _queue(sup_mod, h):
    """A pass over every kind of entry: who is dispatched, in which order,
    and what stays in the queue."""
    out = []
    path = sup_mod._queue_file_path(h.state_dir)
    entries = [
        {'tid': 'T-1', 'reason': 'dispatched'},
        {'tid': 'T-2', 'reason': 'x'},                        # its log is over
        {'tid': 'T-3', 'reason': 'x'},                        # held
        {'tid': 'T-4', 'reason': 'x', 'by': 'person',
         'timestamp': '2020-01-01T00:00:00Z', 'wait_for_blockers': True},
        {'tid': 'T-5', 'reason': 'x'},                        # waits
        {'tid': 'T-2', 'reason': 'x', 'override_terminal': True},
        {'tid': 'T-6', 'reason': 'merge-waits'},
        {'tid': 'T-7', 'reason': 'x'},                        # preamble fails
        {'tid': 'T-8', 'reason': 'x'}, {'tid': 'T-9', 'reason': 'x'}]
    for refused in (False, True):
        path.write_text('not json\n' + ''.join(
            json.dumps(entry) + '\n' for entry in entries))
        (h.state_dir / 'T-2-pipeline.log').write_text(
            '2026-12-11T00:00:00Z|META|outcome|info|completed: ok\n')
        sup_mod._store_set_hold(str(h.state_dir), 'T-3', 'gate', 'h', 'r', 1)
        h.sup._spawn_holds.refused('T-5', 'ENV_REFUSED')
        started = []

        def dispatch(tid, reason):
            started.append([tid, reason])
            return not refused and tid != 'T-7'
        h.sup._max_concurrent = 5
        with mock.patch.object(h.sup, '_dispatch_phase_locked', dispatch), \
                mock.patch.object(h.sup, '_directive_dispatch_wait_locked',
                                  lambda tid: False), h.sup._state_lock:
            consumed = sorted(h.sup._consume_queue_locked())
        out.append([started, consumed, path.read_text().splitlines()])
    h.sup._max_concurrent = 3
    path.unlink()
    return out


def _holds(sup_mod, h):
    """The hold pass and both intakes, for tickets nobody started here."""
    gate = h.sup_gate_hold
    asked, told = [], []

    def probe(_table, tid, row, _log, **kw):
        asked.append([tid, row['hold_kind'], sorted(kw)])
        return gate.GateHoldDecision(*(
            [gate.RELEASE if tid == 'T-3' else gate.HOLD, row['hold_id']]
            + [''] * 9)[:len(gate.GateHoldDecision._fields)])
    (h.state_dir / 'T-10-pipeline.log').write_text(
        f'2026-12-11T00:00:00Z|META|human-hold|waiting|{HOLD}\n')
    sup_mod._store_set_hold(str(h.state_dir), 'T-11', 'human', 'h', 'r', 1)
    with mock.patch.object(gate, 'reconcile_hold', probe), \
            mock.patch.object(gate, 'post_human_hold_comment',
                              lambda *a, **k: told.append(list(a))), \
            mock.patch.object(sup_mod, '_notify_hold',
                              lambda *a, **k: told.append(list(a[2:]))):
        h.sup._hold_reconcile_pass()
        h.sup._human_hold_intake_pass()
        h.sup._gate_hold_intake_pass()
        h.sup._hold_reconcile_pass()
    rows = [[row['tid'], row['hold_kind'], row['hold_id'], row['hold_reason'],
             row['hold_attempts']]
            for row in sup_mod._store_held_tickets(h.state_dir)]
    return [asked, told, rows]


def _counters(phase_dispatch):
    pick = random.Random(11)
    out = []
    for _ in range(200):
        log = [f'T|{pick.choice(LINES)}\n' for _ in range(pick.randint(0, 14))]
        ctl = [f'{pick.choice(("reset", "synthetic"))}|{pick.randint(0, 15)}'
               for _ in range(pick.randint(0, 2))]
        noted = pick.choice((None, log[:3]))
        out.append(phase_dispatch.resolve_loop_counters(
            log, ctl, noted_lines=noted))
    return out


def _runs(h, tid):
    """Three runs of one ticket, the second on another branch."""
    def branch(name):
        return (f'META|branch-context|info|ticket={name};base=main;'
                f'integration=main')
    for generation, name in ((1, 'a'), (3, 'b'), (5, 'b')):
        h.add(branch(name))
        h.sup._facts_first_dispatch(tid, {}, str(h.log))
        h.rec.first_dispatch(tid, generation, h.sup._facts_obs(
            tid, str(h.log)))
        h.drain()
        h.rec.terminal(tid, generation + 1, 'done')
        h.drain()
    found = [[r.get('topic') or r.get('type'), r.get('ext')]
             for r in h.records() if r['kind'] in ('note', 'policy')
             and (r.get('ext') or {}).get('ticket') == tid]
    return [found, [list(n) for n in h.rec.take_notices()]]


def _http(sup_mod, h):
    """`GET /health` and `POST /dispatch` without a socket."""
    handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
    sent = []
    handler._send_json = lambda code, body: sent.append([code, body])
    handler._require_epic_id = lambda: {'epic_id': 'INIT-1', 'resume': True}
    handler.supervisor = h.sup
    handler.supervisor_state = h.sup._health_state
    h.sup._spawn_holds._dropped = {}
    h.sup._spawn_hold_pass()
    handler._handle_health()
    sent[0][1] = sorted(sent[0][1])
    with mock.patch.object(h.sup, 'dispatch_epic',
                           lambda *a, **k: [list(a), k]):
        handler._handle_dispatch()
    return sent


def trace():
    from fleetd import gate_hold, phase_dispatch
    from fleetd import store as store_mod
    from fleetd import supervisor as sup_mod
    from fleetd.tests import _cycle_trace as ct
    from fleetd.tests.test_facts_supervisor import FactsHarness
    printed = io.StringIO()
    # One second for all: held tickets are listed by when their hold began.
    with redirect_stdout(printed), redirect_stderr(printed), \
            mock.patch.object(store_mod, '_now_iso',
                              lambda: '2026-12-11T00:00:00Z'):
        with FactsHarness('simple') as h:
            h.sup_gate_hold = gate_hold
            h.sup._notify_control = lambda *a, **k: True
            got = {'queue': _queue(sup_mod, h),
                   'holds': _holds(sup_mod, h),
                   'counters': _counters(phase_dispatch),
                   'runs': _runs(h, ct.TID),
                   'http': _http(sup_mod, h),
                   'generation': [h.sup._resolve_generation(ct.TID),
                                  h.sup._resolve_generation('T-1')]}
            got['printed'] = printed.getvalue().splitlines()
            text = ct._norm(json.dumps(got, sort_keys=True), h.root)
    return json.loads(re.sub(r'[0-9a-f]{32,}', '@HEX@', text))


if __name__ == '__main__':
    sys.path.insert(0, sys.argv[1])
    print(json.dumps(trace(), indent=1, sort_keys=True))
