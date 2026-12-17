"""One fixed run of everything slice E2d of control-enforcement touched in a
shared function, for the test that a fleetd that is not managed does what it
did before (`test_enforce_questions.py`,
`fixtures/enforce-questions-unmanaged.json`). No worker, no network. To
record it again, run this file with the base version's `fleet-controller`
folder as its argument (its `ticket-auto-pipeline` beside it).
"""

import io
import json
import re
import subprocess
import sys
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

NOTES = ('# Notes\n\n## Open Questions\n\n- [needs-human] Which one is it?\n'
         '- [needs-human]\n* [ ] [needs-human] **Why**  `x`?\n'
         '- [x] [needs-human] Done?\n- [needs-human] ' + 'long ' * 400 + '\n')
LATER = ('# Notes\n\n## Open Questions\n\n'
         '- [needs-human] Which one is it? The left one?\n'
         '- [x] [needs-human] Why `x`?\n')
BLOCK = {'parse_status': 'ok', 'reason': 'stuck | here', 'blocks': 'all',
         'questions': [{'id': 1, 'text': 'Which one?'},
                       {'id': 2, 'text': 'When?', 'options': ['now']}]}


def _human_hold(harness, deployment, sup_mod, gate_hold):
    """A worker's block from the intake to its release, and the attempts."""
    out, ran = [], []

    def run(name, argv, **kwargs):
        env = kwargs.get('env') or {}
        ran.append([name, argv[3:] if name == 'fleet-notify' else argv[-1],
                    env.get('BODY', '')])
        return subprocess.CompletedProcess(argv, 0, '', '')
    with harness('simple') as h, \
            mock.patch.object(gate_hold._helper, 'run_helper', run), \
            mock.patch.object(sup_mod._helper, 'run_helper', run):
        if deployment is not None:
            h.sup._deployment = deployment
        h.sup._notify_control = lambda *a, **k: True
        h.add('META|autonomy|info|auto', 'META|complexity|info|simple')
        h.drain()
        sup_mod._store_record_position(str(h.state_dir), 'TST-1', 'STEP_4')
        for n in range(5):
            before = len(h.log.read_text().splitlines())
            h.add('META|human-hold|waiting|' + json.dumps(BLOCK))
            for answer in (gate_hold.NOT_ANSWERED, gate_hold.UNAVAILABLE,
                           gate_hold.ANSWERED):
                h.events, ran[:] = [], []
                h.sup._human_hold_intake_pass()
                with mock.patch.object(gate_hold, 'probe_human_answer',
                                       lambda *a, **k: (answer, 'x')):
                    h.hold_pass()
                h.drain()
                row = sup_mod._store_get_ticket(str(h.state_dir), 'TST-1')
                out.append([n, answer, h.events, list(ran),
                            [row[k] for k in (
                                'position', 'held', 'hold_kind', 'hold_id',
                                'hold_reason', 'hold_attempts')],
                            h.queued() if hasattr(h, 'queued') else []])
            out.append([re.sub(r'^[^|]*', '', line) for line in
                        h.log.read_text().splitlines()[before:]])
            h.sup._children.remove('TST-1')
    return out


def _questions(harness, facts):
    """What the notes' questions become, gate by gate, and a restart."""
    out = []
    with harness('simple') as h:
        h.sup._notify_control = lambda *a, **k: True
        h.add('META|autonomy|info|auto', 'META|complexity|info|simple')
        for position, text in (('STEP_1', NOTES), ('STEP_2_5', NOTES),
                               ('STEP_4', LATER), ('STEP_5', '')):
            (h.ticket_dir / 'notes.md').write_text(text)
            data = (h.ticket_dir / 'notes.md').read_bytes()
            bullets = facts.read_questions(data)
            changes, present = facts.match_questions({}, bullets)
            out.append([bullets, changes, sorted(present),
                        facts.gather([], data, whole=True)['questions']])
            if position == 'STEP_2_5':
                h.rec.gate('TST-1', 'entry-gate', 0, 1, position,
                           facts.gather([], data, whole=True))
            else:
                h.rec.reaped('TST-1', position, 1,
                             facts.gather([], data, whole=True))
            h.drain()
            out.append([[k, e['text'], e['state']] for k, e in
                        h.rec.facts_of('TST-1')['questions'].items()]
                       if 'questions' in h.rec.facts_of('TST-1') else
                       sorted((h.facts_file() or {}).items()))
        out.append([[r.get('topic'), {k: v for k, v in r['ext'].items()
                                      if k not in ('at', 'blobs')}]
                    for r in h.records() if r['kind'] == 'note'])
        index = facts.FactsIndex()
        for record in h.records():
            index.add(record)
        kept = index.tickets['TST-1']
        out.append([kept.questions, kept.questions_gate_seen,
                    kept.class_gate_seen])
    return out


def trace():
    from fleetd import assurance, facts, gate_hold
    from fleetd import store as store_mod
    from fleetd import supervisor as sup_mod
    from fleetd.tests import _cycle_trace as ct
    from fleetd.tests.test_facts_supervisor import FactsHarness
    two_user = assurance.Deployment(assurance.TRUSTED, True, False, {}, '')
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()), \
            mock.patch.object(store_mod, '_now_iso',
                              lambda: '2026-12-11T00:00:00Z'):
        got = {'human': _human_hold(FactsHarness, None, sup_mod, gate_hold),
               'two-user': _human_hold(FactsHarness, two_user, sup_mod,
                                       gate_hold),
               'questions': _questions(FactsHarness, facts)}
    text = re.sub(r'(/[^/" ]+)*/fleetd-cycle-trace-[A-Za-z0-9_]+', '@DIR@',
                  json.dumps(got, sort_keys=True))
    text = re.sub(r'(/[^/" ]+)+/(?=(ticket-auto-pipeline|fleet-controller)/)',
                  '@REPO@/', text)
    text = re.sub(r'"[0-9a-f]{32}"', '"@ID@"', text)
    got = json.loads(re.sub(r'20\d\d-\d\d-\d\dT[0-9:.]+Z', '@TIME@', text))
    got['two-user'] = ('the same' if got['two-user'] == got['human']
                       else got['two-user'])
    return got


if __name__ == '__main__':
    sys.path.insert(0, sys.argv[1])
    print(json.dumps(trace(), indent=0, sort_keys=True))
