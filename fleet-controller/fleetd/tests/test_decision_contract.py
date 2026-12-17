"""The contract of the decision interface (control-enforcement, slice E4,
task 5.3): `docs/decision-interface.md` and its example file, which the
program that draws the page is written from and tested with.

Each example is asked again here of a real managed supervisor, and the
answer must be the one in the file. What differs from run to run (a
request's id, a time) is replaced by a fixed value first.

The file is frozen at version 1: a field may be added (run this file with
`DECISION_EXAMPLES_WRITE=1`), never taken away or given another meaning.
"""

import hashlib
import json
import os
import re
import sys
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import test_decision_directive as td  # noqa: E402
import test_decision_http as th  # noqa: E402
import test_enforce_approvals as ea  # noqa: E402
from fleetd import decision_http as dh  # noqa: E402

DOCS = HERE.parents[1] / 'docs'
EXAMPLES = DOCS / 'decision-interface-examples.json'
TID = m.TID


def fixed(value, ids):
    """`value` with each request id and time replaced, the ids in the order
    they are seen."""
    text = json.dumps(value, sort_keys=True)
    for found in re.findall(r'(?<![0-9a-f])[0-9a-f]{32}(?![0-9a-f])', text):
        ids.setdefault(found, f'{len(ids) + 1:032x}')
    for found, name in ids.items():
        text = text.replace(found, name)
    return json.loads(re.sub(r'20\d\d-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?Z',
                             '2026-01-01T00:00:00Z', text))


class _Recorder:
    """Notes what goes over a `Page` while a name is set."""

    def __init__(self, page):
        self.page, self.ids, self.out = page, {}, []
        real = page.raw

        def raw(method, url, body=None, headers=None):
            status, data = real(method, url, body, headers)
            if self.name:
                self.out.append({
                    'name': self.name, 'request': fixed({
                        'method': method, 'path': url,
                        **({'body': json.loads(body)} if body else {})},
                        self.ids),
                    'status': status, 'answer': fixed(json.loads(data),
                                                      self.ids)})
                self.name = ''
            return status, data
        self.name, page.raw = '', raw

    def __call__(self, name):
        self.name = name
        return self.page


class Examples(th.Question):
    """`setUp` and the helpers of the question tests; not its tests."""

    test_a_free_text = test_the_options_of_a_worker = None

    def plan_part(self):
        h = self.started()
        bad = '| orders | every order is deleted |'
        h.rec._manifest = lambda tid: {'regression_risks': [
            {'risk': hashlib.sha256(bad.encode()).hexdigest(), 'body': bad},
            {'risk': 'b' * 64, 'body': None}]}
        self.plan(h, f'# Plan\n\nUse {th.SECRET}.\n')
        self.notes(h, '# Notes\n\nOne line.\n')
        ea.dispatch(h, 'STEP_4')
        h.passes()
        tape = _Recorder(self.page(h))
        _, got = tape('list').get('/decisions')
        url = f'/decisions/{got["requests"][0]["request"]}'
        _, shown = tape('plan: show').get(url)
        with mock.patch.object(h.sup, '_self_check', m.self_check(False)):
            tape('plan: fleetd is not ready').click(shown, 'approve')
        tape('plan: a refusal needs a text').click(shown, 'reject')
        self.plan(h, '# Other\n')
        tape('plan: it changed').click(shown, 'approve')
        self.plan(h, f'# Plan\n\nUse {th.SECRET}.\n')
        tape('plan: approve').click(shown, 'approve', client_ref='click-1')
        tape('plan: the same click again').click(shown, 'approve',
                                                 client_ref='click-1')
        tape('plan: another answer after it').click(
            shown, 'reject', 'Too wide.', client_ref='click-2')
        tape('plan: show, decided').get(url)
        tape('withdraw').withdraw('Not like this.', 'click-3')
        tape('no token').raw('GET', '/decisions')
        h.sup._spawn_holds.refused('TST-4', 'PLAN_NOT_SHOWABLE')
        h.sup._spawn_holds.drop('TST-5', 'NO_START_RECORD')
        self.put(h, {'tid': 'TST-2'}, {'tid': 'TST-4'}, {'tid': 'TST-6'})
        h.sup._blocked = {'TST-2': [('INIT-1', 'EPIC_STOPPED')],
                          'TST-6': [('TST-4', 'NOT_DONE')]}
        h.sup._spawn_hold_pass()
        tape('list: tickets that wait').get('/decisions')
        (Path(h.state_dir) / 'stop-INIT-1.json').write_text(json.dumps(
            {'initiative_id': 'INIT-1', 'tickets': ['TST-2', 'TST-3']}))
        tape('resume').post('/resume', {'epic_id': 'INIT-1'})
        tape('resume: nothing is stopped').post('/resume',
                                                {'epic_id': 'INIT-1'})
        return tape.out

    def reject_part(self):
        h, page = self.plan_held()
        tape = _Recorder(page)
        shown = page.open()
        tape('plan: reject').click(shown, 'reject', 'Too wide.',
                                   client_ref='click-1')
        return tape.out

    def question_part(self):
        h, page = self.asked('left', 'right')
        tape = _Recorder(page)
        shown = page.open(th.dh.QUESTION)
        tape('question: show, with options').get(
            f'/decisions/{shown["request"]}')
        tape('question: an option').click(shown, 'right',
                                          client_ref='click-1')
        h, page = self.asked()
        tape.out += (more := _Recorder(page)).out
        shown = page.open(th.dh.QUESTION)
        more('question: a text').click(shown, 'answered', 'The left one.',
                                       client_ref='click-1')
        return tape.out + more.out

    def directive_part(self):
        case = td.Directive('test_confirm')
        self.addCleanup(case.doCleanups)
        case.setUp()
        tape = _Recorder(case.page)
        shown = case.shown()
        tape('directive: show').get(f'/decisions/{shown["request"]}')
        tape('directive: another change').click(
            shown, 'confirm', change='a' * 64)
        tape('directive: reject').click(
            shown, 'reject', change=shown['directive']['change'],
            client_ref='click-1')
        for _ in range(3):
            case.step()
        shown = case.shown()
        tape('directive: show, after a no').get(
            f'/decisions/{shown["request"]}')
        tape('directive: confirm after all').click(
            shown, 'confirm', change=shown['directive']['change'],
            client_ref='click-2')
        return tape.out

    def test_each_one_is_what_fleetd_answers(self):
        got = {'version': dh.VERSION, 'examples': (
            self.plan_part() + self.reject_part() + self.question_part()
            + self.directive_part())}
        if os.environ.get('DECISION_EXAMPLES_WRITE') == '1':
            EXAMPLES.write_text(json.dumps(got, indent=2, ensure_ascii=False)
                                + '\n')
        want = json.loads(EXAMPLES.read_text())
        self.assertEqual([e['name'] for e in got['examples']],
                         [e['name'] for e in want['examples']])
        for mine, frozen in zip(got['examples'], want['examples']):
            with self.subTest(mine['name']):
                self.assertEqual(mine, frozen)

    def test_the_document_names_everything(self):
        text = (DOCS / 'decision-interface.md').read_text()
        flat = ' '.join(text.split())
        for code, (status, sentence) in dh.CODES.items():
            with self.subTest(code):
                self.assertIn(f'| `{code}` | {status} | {sentence} |', flat)
        for route in dh.ROUTES:
            self.assertIn(f'`{route}`', text)

        def names(value):
            if isinstance(value, dict):
                for name, inner in value.items():
                    yield name
                    yield from names(inner)
            elif isinstance(value, list):
                for inner in value:
                    yield from names(inner)
        found = set(names([e.get(key) for e in json.loads(
            EXAMPLES.read_text())['examples'] for key in ('answer',)]
            + [e['request'].get('body') for e in json.loads(
                EXAMPLES.read_text())['examples']]))
        self.assertEqual([n for n in sorted(found) if f'`{n}`' not in text],
                         [])
        for number in (dh.BODY_LIMIT // 1024, dh.TEXT_LIMIT):
            self.assertIn(str(number), text)


if __name__ == '__main__':
    unittest.main()
