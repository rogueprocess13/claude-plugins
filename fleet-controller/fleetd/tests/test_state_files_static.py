"""State file names in fleetd's Python: counted, and the count only goes down.

`fleetd/state_files.tsv` names the files fleetd and the pipeline keep
(control-state-split). The aim is one module, `control_state.py`, that
builds their paths. Until every module uses it, this test counts what is
left outside it and holds the count in
`fixtures/state-files/literal-baseline.tsv`:

- `<module>`: string literals (f-string parts included, docstrings not)
  that hold a state file's name. The name is told by a fragment of its
  catalogue pattern, for example `-pipeline.log` or `spawn-queue.jsonl`.
- `<module>:open`: `open(…)` calls in append or write mode whose path
  expression names the log directory, the exchange directory, a log file,
  the run records, the anchor or a file of the worker zone. Those writes
  go through the hardened writer, `worker_file.py`; the count is zero and
  a bare `open(log_file, 'a')` in a fleetd module fails this test.

A count above the baseline fails and names the module. A count below it
passes and prints a note: lower the baseline in the same change.

Limits: a name built from a module constant is counted where the constant
is defined, not where it is used; a pattern with no fragment of its own
(`*-gen*.json`) is not counted at all. It is a ratchet for one refactor,
not a security control.
"""
import ast
import fnmatch
import re
import sys
import unittest
from pathlib import Path

FLEETD = Path(__file__).resolve().parent.parent
CATALOGUE = FLEETD / 'state_files.tsv'
BASELINE = (Path(__file__).resolve().parent / 'fixtures' / 'state-files'
            / 'literal-baseline.tsv')

# The one module that may name state files.
RESOLVER = 'control_state.py'

MIN_FRAGMENT = 6
# Pieces of a pattern that also occur in names that are no state file
# (a skill name, a gate-stop code). Such a pattern is told as a whole.
GENERIC = {'ticket-auto-', 'log-dir', 'issues-'}
# Path expressions that mean "a worker can write here".
WORKER_PATH_WORDS = ('log_dir', '_pipeline_log', 'exchange_dir', 'log_file',
                     'runs_file', 'anchor')
WRITE_MODES = ('a', 'w', 'x')


def load_catalogue(path=CATALOGUE):
    rows = []
    for line in path.read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            rows.append(line.split('\t'))
    return rows


def _fragment(pattern):
    """The longest constant piece of a pattern, or '' when none tells it."""
    name = pattern.rsplit('/', 1)[-1]
    pieces = [p for p in name.split('*') if len(p) >= MIN_FRAGMENT
              and p not in GENERIC and any(c.isalpha() for c in p)
              # An extension alone tells nothing.
              and not (p.startswith('.') and p.count('.') == 1
                       and '-' not in p and '_' not in p)]
    return max(pieces, key=len) if pieces else ''


def fragments(rows):
    """({fragment}, {worker-zone fragment}, [patterns with no fragment])."""
    every, worker, bare = set(), set(), []
    for row in rows:
        fragment = _fragment(row[1])
        if not fragment:
            bare.append(row[1])
            continue
        every.add(fragment)
        if row[2] == 'worker':
            worker.add(fragment)
    return every, worker, bare


def _docstrings(tree):
    found = set()
    for node in ast.walk(tree):
        if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef,
                             ast.AsyncFunctionDef)):
            body = node.body
            if (body and isinstance(body[0], ast.Expr)
                    and isinstance(body[0].value, ast.Constant)
                    and isinstance(body[0].value.value, str)):
                found.add(id(body[0].value))
    return found


def _told_by(text, every, patterns):
    """The fragment or whole pattern that tells `text` as a state file."""
    for fragment in sorted(every, key=lambda f: (-len(f), f)):
        if fragment in text:
            return fragment
    if '*' in text:
        # An f-string: its variables are `*`. Try the patterns as a whole.
        concrete = text.replace('*', 'X')
        for pattern in patterns:
            if fnmatch.fnmatchcase(concrete, '*' + pattern):
                return pattern
    return ''


def count_literals(source, every, patterns=()):
    """[(line, what told it)] for each string literal naming a state file.

    An f-string is one literal: its variables read as `*`, so a name with
    no fragment of its own (`{tid}-gen{n}.json`) is told by its pattern.
    """
    tree = ast.parse(source)
    skip = _docstrings(tree)
    hits = []
    for node in ast.walk(tree):
        if isinstance(node, ast.JoinedStr):
            text = re.sub(r'\*+', '*', ''.join(
                v.value if isinstance(v, ast.Constant) else '*'
                for v in node.values))
            skip.update(id(v) for v in node.values)
        elif (isinstance(node, ast.Constant) and isinstance(node.value, str)
              and id(node) not in skip):
            text = node.value.replace('*', '')
        else:
            continue
        told = _told_by(text, every, patterns)
        if told:
            hits.append((node.lineno, told))
    return sorted(hits)


def _open_mode(call):
    mode = None
    if len(call.args) > 1:
        mode = call.args[1]
    for keyword in call.keywords:
        if keyword.arg == 'mode':
            mode = keyword.value
    if isinstance(mode, ast.Constant) and isinstance(mode.value, str):
        return mode.value
    return 'r' if mode is None else '?'


def count_worker_opens(source, worker):
    """[line] of each open() in a write mode on a worker-zone path."""
    tree = ast.parse(source)
    hits = []
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        func = node.func
        if isinstance(func, ast.Name) and func.id == 'open' and node.args:
            target = node.args[0]
        elif isinstance(func, ast.Attribute) and func.attr == 'open':
            # Path(...).open('a'): the path is the receiver.
            target = func.value
            node = ast.Call(func=func, args=[target] + node.args,
                            keywords=node.keywords, lineno=node.lineno)
        else:
            continue
        if not any(m in _open_mode(node) for m in WRITE_MODES):
            continue
        text = ast.get_source_segment(source, target) or ''
        if (any(word in text for word in WORKER_PATH_WORDS)
                or any(fragment in text for fragment in worker)):
            hits.append(node.lineno)
    return hits


def hits(fleetd=FLEETD):
    """{key: [(line, what told it)]} over fleetd's modules."""
    rows = load_catalogue()
    # Whole patterns, for the names with no fragment. A name that is all
    # variable (`*.json` under a directory) tells nothing and is left out.
    patterns = [name for name in
                (row[1].rsplit('/', 1)[-1] for row in rows
                 if not _fragment(row[1]))
                if any(len(piece) >= 4 and not piece.startswith('.')
                       for piece in name.split('*'))]
    every, worker, _bare = fragments(rows)
    found = {}
    for path in sorted(fleetd.glob('*.py')):
        if path.name == RESOLVER:
            continue
        source = path.read_text()
        literals = count_literals(source, every, patterns)
        opens = [(line, 'open() in a write mode')
                 for line in count_worker_opens(source, worker)]
        if literals:
            found[path.name] = literals
        if opens:
            found[path.name + ':open'] = opens
    return found


def measure(fleetd=FLEETD):
    """{key: count} over fleetd's modules, zero counts left out."""
    return {key: len(lines) for key, lines in hits(fleetd).items()}


def over_report(over, found):
    """The failure text: each module above its baseline, with its lines."""
    out = ['modules that name more state files than the baseline allows:']
    for key, allowed, count in over:
        out.append(f'  {key}: {count} now, baseline {allowed}. Every hit'
                   f' (the new one is among them):')
        for line, told in found.get(key, []):
            out.append(f'    {key.split(":")[0]}:{line}  {told}')
    out.append(
        'What to do: for a kind control_state.path() builds (see'
        ' control_state.kinds(): the hook record, stop files, background'
        ' ledger, accepted hook copy, board cursor, notifier state and'
        ' pidfile only), build the path there. For any other state file'
        ' there is no resolver yet: raise the count in'
        ' fixtures/state-files/literal-baseline.tsv and put a "# " comment'
        ' line directly above it that gives the reason.')
    return '\n'.join(out)


def load_baseline(path=BASELINE):
    rows = {}
    for line in path.read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            fields = line.split('\t')
            rows[fields[0]] = int(fields[1])
    return rows


def compare(counts, baseline):
    """(over, under): keys above the baseline, keys below it."""
    over = sorted((key, baseline.get(key, 0), count)
                  for key, count in counts.items()
                  if count > baseline.get(key, 0))
    under = sorted((key, allowed, counts.get(key, 0))
                   for key, allowed in baseline.items()
                   if counts.get(key, 0) < allowed)
    return over, under


class Fragments(unittest.TestCase):

    def setUp(self):
        self.every, self.worker, self.bare = fragments(load_catalogue())

    def test_the_known_names_have_a_fragment(self):
        for fragment in ('-pipeline.log', 'spawn-queue.jsonl', '-hook.json',
                         '-exit.json', 'kill-requests', 'runs.jsonl',
                         '-fence', '-bgpids.txt'):
            with self.subTest(fragment=fragment):
                self.assertTrue(
                    any(fragment in known for known in self.every), fragment)

    def test_no_fragment_is_a_bare_extension(self):
        for fragment in self.every:
            with self.subTest(fragment=fragment):
                self.assertNotIn(fragment, ('.jsonl', '.ndjson', '.stderr'))
                self.assertGreaterEqual(len(fragment), MIN_FRAGMENT)

    def test_the_uncounted_patterns_are_the_known_few(self):
        # A pattern with no fragment is not counted; keep the list short.
        # 13: `<ticket>.facts` and `<ticket>.plan` in a worker's exchange
        # folder, which only `exchange.place` writes.
        self.assertLessEqual(len(self.bare), 13, self.bare)
        self.assertFalse(GENERIC & self.every)

    def test_the_worker_zone_has_fragments(self):
        self.assertIn('-pipeline.log', self.worker)
        self.assertTrue(self.worker < self.every)


class Baseline(unittest.TestCase):

    def test_no_module_is_above_its_baseline(self):
        found = hits()
        over, under = compare({k: len(v) for k, v in found.items()},
                              load_baseline())
        for key, allowed, count in under:
            print(f'\nnote: state-file names in {key}: {count}, baseline'
                  f' {allowed}. Lower the baseline in'
                  f' fixtures/state-files/literal-baseline.tsv.',
                  file=sys.stderr)
        if over:
            self.fail(over_report(over, found))

    def test_the_baseline_names_only_modules_that_exist(self):
        for key in load_baseline():
            with self.subTest(key=key):
                self.assertTrue((FLEETD / key.split(':')[0]).is_file(), key)
                self.assertNotEqual(key.split(':')[0], RESOLVER)

    def test_the_scan_counts_something(self):
        # A scan that finds nothing would pass everything.
        counts = measure()
        self.assertGreater(counts.get('supervisor.py', 0), 10)
        self.assertGreater(sum(counts.values()), 30)


class SelfCheck(unittest.TestCase):
    """Each form of a new name is counted, and a higher count fails."""

    EVERY = {'-pipeline.log', '-hook.json', 'spawn-queue.jsonl'}
    WORKER = {'-pipeline.log'}

    def test_a_bare_append_to_a_log_file_is_counted(self):
        source = ("with open(log_file, 'a') as fh:\n    pass\n"
                  "with open(runs_file, 'a') as fh:\n    pass\n"
                  "with open(other, 'a') as fh:\n    pass\n"
                  "with open(log_file) as fh:\n    pass\n")
        self.assertEqual(count_worker_opens(source, self.WORKER), [1, 3])

    def test_no_module_has_a_bare_write_into_a_worker_directory(self):
        # The hardened writer is the one way in (worker_file.py).
        opens = {key: lines for key, lines in hits().items()
                 if key.endswith(':open')}
        self.assertEqual(opens, {})

    def test_a_literal_is_counted(self):
        hits = count_literals("name = 'fleet-x-spawn-queue.jsonl'\n",
                              self.EVERY)
        self.assertEqual(hits, [(1, 'spawn-queue.jsonl')])

    def test_an_f_string_with_no_fragment_is_told_by_its_pattern(self):
        source = ("a = f'ticket-auto-{tid}-{kind}-stop'\n"
                  "b = f'{tid}-gen{n}.json'\n"
                  "c = f'/ticket-auto-pipeline:ticket-auto {tid}'\n")
        hits = count_literals(source, self.EVERY,
                              ['ticket-auto-*-*-stop', '*-gen*.json'])
        self.assertEqual(hits, [(1, 'ticket-auto-*-*-stop'),
                                (2, '*-gen*.json')])

    def test_an_f_string_is_counted(self):
        hits = count_literals(
            "p = f'{state_dir}/{tid}-gen{gen}-hook.json'\n", self.EVERY)
        self.assertEqual(hits, [(1, '-hook.json')])

    def test_a_path_join_is_counted(self):
        hits = count_literals(
            "p = Path(state_dir) / f'{tid}-pipeline.log'\n"
            "q = os.path.join(state_dir, tid + '-hook.json')\n", self.EVERY)
        self.assertEqual(hits, [(1, '-pipeline.log'), (2, '-hook.json')])

    def test_a_docstring_and_an_unrelated_string_are_not_counted(self):
        source = ('def f():\n'
                  '    """Reads <tid>-pipeline.log."""\n'
                  "    return 'pipeline' + '.json'\n")
        self.assertEqual(count_literals(source, self.EVERY), [])

    def test_a_bare_open_on_a_worker_path_is_counted(self):
        source = '\n'.join([
            "with open(_pipeline_log_path(state_dir, tid), 'a') as fh: pass",
            "with open(os.path.join(log_dir, name), 'w') as fh: pass",
            "with open(f'{d}/{tid}-pipeline.log', mode='a') as fh: pass",
            "with (exchange_dir(tid) / 'x').open('w') as fh: pass",
            "with open(_pipeline_log_path(state_dir, tid)) as fh: pass",
            "with open(state_dir / 'queue', 'a') as fh: pass",
            "with open(log_dir / 'x', 'rb') as fh: pass",
        ])
        self.assertEqual(count_worker_opens(source, self.WORKER),
                         [1, 2, 3, 4])

    def test_the_failure_names_the_lines_and_the_way_out(self):
        text = over_report(
            [('a.py', 1, 2), ('b.py:open', 0, 1)],
            {'a.py': [(10, '-hook.json'), (42, '-pipeline.log')],
             'b.py:open': [(7, 'open() in a write mode')],
             'quiet.py': [(3, '-fence')]})
        for expected in ('a.py: 2 now, baseline 1', 'a.py:10  -hook.json',
                         'a.py:42  -pipeline.log', 'b.py:7  open()',
                         'literal-baseline.tsv', 'comment',
                         'control_state.kinds()'):
            self.assertIn(expected, text)
        self.assertNotIn('quiet.py', text)

    def test_a_higher_count_fails_and_a_lower_one_is_a_note(self):
        over, under = compare({'a.py': 3, 'b.py': 1, 'new.py': 1},
                              {'a.py': 2, 'b.py': 4, 'gone.py': 2})
        self.assertEqual(over, [('a.py', 2, 3), ('new.py', 0, 1)])
        self.assertEqual(under, [('b.py', 4, 1), ('gone.py', 2, 0)])


if __name__ == '__main__':
    sys.exit(unittest.main())
