"""The rule of control enforcement (`fleetd/enforce.py`, slice E1).

The whole table (`fixtures/enforce-table.tsv`) over every possible input,
who begins a run, `ready`, and the level of a ledger record. Pure functions:
no file but the two tables is read.
"""

import ast
import itertools
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance as a  # noqa: E402
from fleetd import enforce as e  # noqa: E402

HERE = Path(__file__).resolve().parent
TABLE = HERE / 'fixtures' / 'enforce-table.tsv'
DISPATCH = (HERE.parents[2] / 'ticket-auto-pipeline' / 'skills'
            / 'ticket-flow' / 'dispatch-table.json')
COLUMNS = e.Inputs._fields[1:]

NO_FILE = a.NO_FILE
BAD = a.Deployment(a.BAD, True, False, {}, 'FILE_WRITABLE')
TWO_USER = a.Deployment(a.TRUSTED, True, False, {}, '')
MANAGED = a.Deployment(a.TRUSTED, True, True, {}, '')


def possible(values):
    """Whether these inputs can occur together."""
    i = dict(zip(COLUMNS, values))
    nobody = i['person'] == 'none'
    # A run and a plan belong to a decision, and only to one.
    if (i['person_run'] == '') != nobody or (i['person_plan'] == '') != nobody:
        return False
    # "A 'no' later than this run's STEP_4" needs a "no" of this run and
    # such a record.
    if i['no_after'] and not (i['person'] == 'no' and i['step4']
                              and i['person_run'] == 'this'):
        return False
    return True


def rows():
    for number, line in enumerate(TABLE.read_text().splitlines(), 1):
        if line.startswith('#') or not line.strip():
            continue
        cells = line.split('\t')
        assert len(cells) == 15, f'line {number}: {len(cells)} cells'
        yield number, cells


def expand(column, cell):
    if cell == '*':
        return e.VALUES[column]
    words = ['' if w == '-' else w for w in cell.split(',')]
    if column in ('step4', 'no_after', 'reconciled'):
        words = [{'yes': True, 'no': False}[w] for w in words]
    for word in words:
        assert word in e.VALUES[column], (column, word)
    return words


class Table(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.steps = dispatch_steps()
        cls.answers, cls.clashes = {}, []
        for number, cells in rows():
            answer = e.Answer(cells[13], '' if cells[14] == '-'
                              else cells[14])
            lists = [expand(c, cell) for c, cell in zip(COLUMNS, cells[1:13])]
            for step in cells[0].split(','):
                for values in itertools.product(*lists):
                    if not possible(values):
                        continue
                    before = cls.answers.setdefault((step,) + values, answer)
                    if before != answer:
                        cls.clashes.append((number, step, values))

    def test_no_two_rows_disagree(self):
        self.assertEqual(self.clashes[:3], [])

    def test_every_step_of_the_dispatch_table_has_a_row(self):
        self.assertEqual({key[0] for key in self.answers}, set(self.steps))

    def test_every_possible_input_is_in_a_row(self):
        inputs = [v for v in itertools.product(*(e.VALUES[c]
                                                 for c in COLUMNS))
                  if possible(v)]
        missing = [(step, v) for step in self.steps for v in inputs
                   if (step,) + v not in self.answers]
        self.assertEqual(missing[:3], [])
        self.assertEqual(len(self.answers), len(inputs) * len(self.steps))

    def test_judge_gives_the_answer_of_the_row(self):
        wrong = [(key, e.judge(e.Inputs(*key)), answer)
                 for key, answer in self.answers.items()
                 if e.judge(e.Inputs(*key)) != answer]
        self.assertEqual(wrong[:3], [])

    def test_the_words_are_the_listed_ones(self):
        for answer in set(self.answers.values()):
            if answer.kind == e.HOLD:
                self.assertIn(answer.arg, e.HOLD_REASONS)
            elif answer.kind == e.WAIT:
                self.assertIn(answer.arg, e.WAIT_CODES)
            elif answer.kind == e.BACK:
                self.assertIn(answer.arg, self.steps)
            elif answer.kind == e.STOP:
                self.assertEqual(answer.arg, e.RECONCILE_NOT_FINISHED)
            else:
                self.assertIn(answer, ((e.SPAWN, ''), (e.POLICY, '')))

    def test_t92_auto_never_holds_on_a_class(self):
        """In `auto` the class changes no answer, and without a question
        and a "no" there is no hold at all."""
        for key, answer in self.answers.items():
            if key[1] != 'auto':
                continue
            for cls in e.VALUES['cls']:
                self.assertEqual(
                    self.answers[key[:2] + (cls,) + key[3:]], answer)
            if key[3] == 'none' and key[4] in ('none', 'yes'):
                self.assertNotEqual(answer.kind, e.HOLD, key)


#: The retired comment reconcile step. No table row names it any more, but
#: an older fleetd's stored position may, so the rule keeps an answer for it.
RETIRED_STEPS = ['STEP_5_5']


def dispatch_steps():
    steps = [row['step_id']
             for row in json.loads(DISPATCH.read_text())['steps']]
    assert not set(RETIRED_STEPS) & set(steps), steps
    return steps + RETIRED_STEPS


GOOD = e.Inputs('STEP_4', 'auto', 'simple', 'none', 'none', '', '', 'same',
                'ok', False, False, False, 'none')


class Rule(unittest.TestCase):

    def test_a_value_outside_the_lists_waits(self):
        self.assertEqual(e.judge(GOOD).kind, e.SPAWN)
        for name in GOOD._fields:
            for bad in ('x', None, 1, [], {}):
                with self.subTest(name=name, bad=bad):
                    self.assertEqual(e.judge(GOOD._replace(**{name: bad})),
                                     ('wait', 'JUDGE_INPUT'))

    def test_need(self):
        self.assertEqual(e.need('auto', '', 'none'), e.POLICY)
        self.assertEqual(e.need('auto', 'complex', 'yes'), e.POLICY)
        self.assertEqual(e.need('semi-auto', 'simple', 'none'), e.POLICY)
        for args in (('auto', 'simple', 'no'), ('auto', 'simple', 'untied'),
                     ('semi-auto', 'complex', 'none'),
                     ('semi-auto', '', 'none'), ('manual', 'simple', 'none'),
                     ('', 'simple', 'none'), ('odd', 'simple', 'none')):
            self.assertEqual(e.need(*args), e.PERSON, args)

    def test_aux(self):
        spawn, wait = ('spawn', ''), ('wait', 'NO_START_RECORD')
        self.assertEqual(e.judge_aux('inspector', True, True), spawn)
        self.assertEqual(e.judge_aux('inspector', True, False), wait)
        self.assertEqual(e.judge_aux('prescan', True, False), spawn)
        self.assertEqual(e.judge_aux('prescan', False, True), wait)
        self.assertEqual(e.judge_aux('other', True, True), wait)

    def test_merge_code_in_its_order(self):
        self.assertEqual(e.merge_code(False, 'manual', 'some'), 'NOT_READY')
        self.assertEqual(e.merge_code(True, 'manual', 'some'),
                         'QUESTION_OPEN')
        self.assertEqual(e.merge_code(True, 'auto', 'unknown'),
                         'QUESTION_OPEN')
        self.assertEqual(e.merge_code(True, 'semi-auto', 'none'),
                         'PERSON_MERGES')
        self.assertEqual(e.merge_code(True, '', 'none'), 'PERSON_MERGES')
        self.assertEqual(e.merge_code(True, 'auto', 'none'), '')

    def test_it_imports_the_deployment_file_and_nothing_else(self):
        tree = ast.parse(Path(e.__file__).read_text())
        names = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                names |= {alias.name for alias in node.names}
            elif isinstance(node, ast.ImportFrom):
                names |= {f'{node.module}.{alias.name}'
                          for alias in node.names}
        self.assertEqual(names, {'collections.namedtuple',
                                 'fleetd.assurance'})


LEDGER = '2026-12-10T08:00:00Z'
CLICK = '2026-12-10T09:00:00Z'
LATER = '2026-12-10T10:00:00Z'
OLD = '2026-12-09T09:00:00Z'


class StartRule(unittest.TestCase):

    def check(self, want, by, entry, start=None, epoch=0, done=False,
              ledger=LEDGER):
        self.assertEqual(e.start_rule(by, entry, start, epoch, done, ledger),
                         want)

    def test_never_started(self):
        self.check(('drop', 0), '', CLICK)
        self.check(('record', 1), 'person', CLICK)
        self.check(('record', 1), 'person', LEDGER)

    def test_an_entry_older_than_the_ledger_is_dropped(self):
        self.check(('drop', 0), 'person', OLD)
        self.check(('drop', 0), 'person', CLICK, ledger='')

    def test_the_same_entry_is_used_once(self):
        start = {'epoch': 1, 'entry': CLICK}
        self.check(('go', 1), 'person', CLICK, start, 1)
        self.check(('drop', 1), 'person', CLICK, start, 1, done=True)

    def test_a_second_click_goes_on_in_the_same_run(self):
        start = {'epoch': 1, 'entry': CLICK}
        self.check(('record', 1), 'person', LATER, start, 1)
        self.check(('record', 2), 'person', LATER, start, 1, done=True)

    def test_the_entry_of_the_start_record_is_used_up(self):
        start = {'epoch': 1, 'entry': CLICK}
        self.check(('go', 1), 'person', CLICK, start, 1)
        self.check(('drop', 1), 'person', CLICK, start, 1, done=True)

    def test_an_older_one_is_refused(self):
        start = {'epoch': 1, 'entry': LATER}
        for done in (False, True):
            self.check(('refuse', 1), 'person', CLICK, start, 1, done=done)

    def test_one_from_before_the_end_of_the_run_is_refused(self):
        start = {'epoch': 1, 'entry': LEDGER}
        for ended, want in ((LATER, ('refuse', 1)), (CLICK, ('record', 2)),
                            ('', ('record', 2))):
            self.assertEqual(tuple(e.start_rule(
                'person', CLICK, start, 1, True, LEDGER, ended)), want)

    def test_an_entry_nobody_made(self):
        start = {'epoch': 1, 'entry': CLICK}
        self.check(('go', 1), '', LATER, start, 1)
        self.check(('drop', 1), '', LATER, start, 1, done=True)
        self.check(('drop', 1), 'restart', LATER, start, 1, done=True)

    def test_a_broken_timestamp_never_records(self):
        start = {'epoch': 1, 'entry': CLICK}
        for bad in ('', None, 5, '2026-12-10T09:00:00', LATER + 'x',
                    '2026-12-10T10:00:00.5Z', '2026-12-10 10:00:00Z',
                    '2026-12-10T10:00:00+00:00'):
            with self.subTest(bad=bad):
                self.check(('refuse', 0), 'person', bad)
                self.check(('refuse', 1), 'person', bad, start, 1)
                self.check(('refuse', 1), 'person', bad, start, 1, done=True)


class Level(unittest.TestCase):

    def test_strict(self):
        self.assertEqual([e.strict(d) for d in (NO_FILE, TWO_USER, MANAGED,
                                                BAD)],
                         [False, False, True, True])

    def test_ready(self):
        passed = SimpleNamespace(passed=True)
        failed = SimpleNamespace(passed=False)
        good = SimpleNamespace(usable=lambda: True)
        bad = SimpleNamespace(usable=lambda: False)
        for dep in (NO_FILE, TWO_USER):
            self.assertEqual(e.ready(dep, None, None), (True, ''))
        for dep, check, recorder, code in (
                (BAD, passed, good, 'DEPLOYMENT_NOT_TRUSTED'),
                (MANAGED, None, good, 'SELF_CHECK_FAILED'),
                (MANAGED, failed, None, 'SELF_CHECK_FAILED'),
                (MANAGED, passed, None, 'RECORDER_MISSING'),
                (MANAGED, passed, bad, 'LEDGER_NOT_USABLE')):
            self.assertEqual(e.ready(dep, check, recorder), (False, code))
        self.assertEqual(e.ready(MANAGED, passed, good), (True, ''))

    def test_record_level(self):
        self.assertEqual([e.record_level(d)() for d in (
            NO_FILE, TWO_USER, BAD, MANAGED)],
            ['cooperative'] * 3 + ['enforced'])

    def test_not_enforced(self):
        def record(kind, level):
            return {'kind': kind, 'assurance': level}
        first = record('genesis', 'enforced')
        self.assertFalse(e.not_enforced([]))
        self.assertFalse(e.not_enforced([first, record('note',
                                                       'cooperative')]))
        self.assertTrue(e.not_enforced([record('genesis', 'cooperative')]))
        for kind in ('decision', 'policy'):
            self.assertFalse(e.not_enforced([first, record(kind,
                                                           'enforced')]))
            self.assertTrue(e.not_enforced([first, record(kind,
                                                          'cooperative')]))


if __name__ == '__main__':
    unittest.main()
