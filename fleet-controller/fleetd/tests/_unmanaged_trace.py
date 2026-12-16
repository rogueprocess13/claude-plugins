"""One fixed run of the recorder and the decision rules, for the test that an
unmanaged fleetd writes the same bytes as before control-enforcement E1
(`test_enforce_records.py`). The clock and every random id are fixed, so the
result can be compared with the file recorded at the base version
(`fixtures/enforce-unmanaged.json`). To record it again, run this file with
the base version's `fleet-controller` folder as its argument.
"""

import contextlib
import itertools
import json
import os
import sys
from pathlib import Path
from unittest import mock

TID = 'TST-7'
NOW = 1796724000
NOTES = (b'# Notes\n\n## Complexity\n\n**Score:** simple\n\n'
         b'## Open Questions\n\n- [needs-human]\n'
         b'- [needs-human] Which session store do we use?\n')
OPERATOR = {'id': 'U0EXAMPLE', 'team': 'T0EXAMPLE'}


def trace(root, **recorder_kwargs):
    from fleetd import content_id as cid
    from fleetd import decisions as dc
    from fleetd import facts as f
    from fleetd import ledger as lg
    root = Path(root)
    tdir = root / 'repos' / f'{TID}--thing'
    tdir.mkdir(parents=True)
    (tdir / 'simple-fix.md').write_bytes(b'# Simple fix\n')
    (tdir / 'notes.md').write_bytes(NOTES)
    ids = itertools.count(1)
    lines, notices, answers = [], [], []
    with contextlib.ExitStack() as stack:
        for target, name, value in (
                (f.secrets, 'token_hex', lambda n: f'{next(ids):0{2 * n}x}'),
                (lg, '_own_version', lambda: '0.0.0'),
                (f.time, 'time', lambda: NOW)):
            stack.enter_context(mock.patch.object(target, name, value))
        rec = f.Recorder(
            root / 'ledger', root / 'pending.jsonl', root / 'facts',
            repos_root=lambda tid: str(root / 'repos'),
            manifest=lambda tid: None,
            notify=lambda tid, text: notices.append([tid, text]),
            log=lines.append, clock=lambda: NOW, threaded=False,
            **recorder_kwargs)

        def obs():
            return f.gather(
                ['2026-12-11T00:00:00Z|META|autonomy|info|auto'],
                f.read_notes(TID, str(root / 'repos')), whole=True)

        rec.first_dispatch(TID, 1, obs())
        rec.gate(TID, 'entry-gate', 1, 1, 'STEP_2_5', obs())
        rec.spawned(TID, 'STEP_4', 2)
        rec.drain_once()
        facts_file = (root / 'facts' / f'{TID}.facts').read_text()
        rec.reaped(TID, 'STEP_4', 2, obs())
        rec.reaped(TID, 'STEP_4_5', 3, obs())
        rec.terminal(TID, 3, 'done')
        rec.first_dispatch(TID, 4, obs())
        rec.drain_once()

        def compute():
            return cid.compute(TID, 'plan-approval', 'plan-v1',
                               cid.PlanSources(str(tdir), cid.PLAN_SIMPLE))

        asked = dc.create_request(rec.ledger, TID, 'plan-approval', compute,
                                  'approve-plan', ['approve', 'reject'])
        for answer in ('approve', 'approve', 'reject'):
            got = dc.record_decision(
                rec.ledger, asked.record['request'], answer, dict(OPERATOR),
                'dashboard', None, asked.record['content_id'],
                asked.record['snapshot']['sha256'], lambda *_: True, compute)
            answers.append([got.code, got.duplicate])
        health = rec.health()
    return json.loads(json.dumps({
        'ledger': (root / 'ledger' / lg.FIRST_FILE).read_text().splitlines(),
        'head': (root / 'ledger.head.json').read_text(),
        'facts_file': facts_file.splitlines(),
        'files': sorted(os.path.relpath(p, root) for p in root.rglob('*')),
        'lines': lines, 'notices': notices, 'answers': answers,
        'health': health}))


if __name__ == '__main__':
    import tempfile
    sys.path.insert(0, sys.argv[1])
    with tempfile.TemporaryDirectory() as tmp:
        print(json.dumps(trace(tmp), indent=1, sort_keys=True))
