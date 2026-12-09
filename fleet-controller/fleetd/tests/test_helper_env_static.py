"""fleetd's whole environment is copied in two modules only.

`fleetd/helper.py` and `fleetd/worker_env.py` build the environment of a
process fleetd starts. A copy of all of `os.environ` anywhere else in
`fleetd/*.py` is a second builder: a later narrowing of the helper
environment would not reach it. Four forms are counted (AST, no import of
the scanned modules):

    os.environ.copy()        dict(os.environ)
    {**os.environ, ...}      env=os.environ   (a keyword of any call)

The sites that exist today are in
`fixtures/helper-env/whole-env-baseline.tsv`, a count per module. A count
above its line fails; a count below prints a note to lower the line, and a
line for a module with none fails, so the file only shrinks.

How to fix a failure: ask `helper.environ_with({...})` for fleetd's
environment plus the names the site sets, or give the helper no `env` at
all when it sets none.

Out of scope, on purpose: reading single names (`os.environ.get`), passing
`os.environ` to a function as a plain argument (the builders take it that
way), and an environment built from another dict. This keeps honest code in
one place. It is not a security control: fleetd, its helpers and its
workers are one Linux user.
"""
import ast
import sys
import unittest
from pathlib import Path

FLEETD = Path(__file__).resolve().parent.parent
BASELINE = (Path(__file__).resolve().parent / 'fixtures' / 'helper-env'
            / 'whole-env-baseline.tsv')
# The two modules that may copy the whole environment.
BUILDERS = ('helper.py', 'worker_env.py')

FIX = ('use helper.environ_with({...}) (fleetd/helper.py), or give the '
       'helper no env when the site sets no name; only fleetd/helper.py and '
       'fleetd/worker_env.py may copy the whole environment')


def _is_environ(node):
    """`os.environ`, or a bare `environ` imported from `os`."""
    if isinstance(node, ast.Attribute):
        return (node.attr == 'environ' and isinstance(node.value, ast.Name)
                and node.value.id == 'os')
    return isinstance(node, ast.Name) and node.id == 'environ'


def whole_env_copies(source):
    """[(line, form)] for every whole-environment copy in `source`."""
    found = []
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.Call):
            func = node.func
            if (isinstance(func, ast.Attribute) and func.attr == 'copy'
                    and _is_environ(func.value)):
                found.append((node.lineno, 'os.environ.copy()'))
            if (isinstance(func, ast.Name) and func.id == 'dict'
                    and any(_is_environ(arg) for arg in node.args)):
                found.append((node.lineno, 'dict(os.environ)'))
            if isinstance(func, ast.Name) and func.id == 'dict' and any(
                    kw.arg is None and _is_environ(kw.value)
                    for kw in node.keywords):
                found.append((node.lineno, 'dict(**os.environ)'))
            for kw in node.keywords:
                if kw.arg == 'env' and _is_environ(kw.value):
                    found.append((node.lineno, 'env=os.environ'))
        elif isinstance(node, ast.Dict):
            for key, value in zip(node.keys, node.values):
                if key is None and _is_environ(value):
                    found.append((node.lineno, '{**os.environ}'))
    return sorted(found)


def scan():
    """{module: [(line, form)]} for fleetd's own modules but the builders."""
    out = {}
    for path in sorted(FLEETD.glob('*.py')):
        if path.name in BUILDERS:
            continue
        copies = whole_env_copies(path.read_text())
        if copies:
            out[path.name] = copies
    return out


def read_baseline():
    out = {}
    for line in BASELINE.read_text().splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        module, count = line.split('\t')
        out[module] = int(count)
    return out


def compare(found, baseline):
    """(over, under): messages for modules above and below their line."""
    over, under = [], []
    for module in sorted(set(found) | set(baseline)):
        sites = found.get(module, [])
        line = baseline.get(module, 0)
        if len(sites) > line:
            where = ', '.join(f'line {n} {form}' for n, form in sites)
            over.append(
                f'fleetd/{module}: {len(sites)} whole-environment copies, '
                f'baseline {line} ({where}). {FIX}.')
        elif len(sites) < line:
            under.append(
                f'fleetd/{module}: {len(sites)} whole-environment copies, '
                f'baseline {line}: lower the line in '
                f'{BASELINE.relative_to(FLEETD)}'
                + (' (remove it)' if not sites else ''))
    return over, under


class WholeEnvironmentCopies(unittest.TestCase):
    def test_no_module_is_above_its_line(self):
        over, under = compare(scan(), read_baseline())
        for note in under:
            print(f'NOTE whole-environment baseline: {note}',
                  file=sys.stderr)
        self.assertEqual(over, [], '\n' + '\n'.join(over))

    def test_a_line_for_a_module_with_none_must_go(self):
        found = scan()
        stale = sorted(m for m in read_baseline() if m not in found)
        self.assertEqual(
            stale, [],
            f'no whole-environment copy is left in {stale}: remove the '
            f'line from {BASELINE.name}; the file only shrinks')

    def test_the_baseline_names_only_real_modules_and_no_builder(self):
        names = {p.name for p in FLEETD.glob('*.py')}
        baseline = read_baseline()
        self.assertEqual(sorted(set(baseline) - names), [])
        self.assertEqual([m for m in BUILDERS if m in baseline], [])

    def test_the_module_that_starts_most_helpers_has_none(self):
        self.assertNotIn('supervisor.py', scan())
        self.assertNotIn('supervisor.py', read_baseline())

    def test_the_builders_are_where_the_copies_are(self):
        for name in BUILDERS:
            with self.subTest(module=name):
                self.assertTrue((FLEETD / name).is_file())
        helper_source = (FLEETD / 'helper.py').read_text()
        self.assertIn('def environ_with', helper_source)

    def test_each_form_is_found(self):
        cases = {
            'import os\nx = os.environ.copy()\n': 'os.environ.copy()',
            'import os\nx = dict(os.environ)\n': 'dict(os.environ)',
            'import os\nx = dict(os.environ, A="1")\n': 'dict(os.environ)',
            'import os\nx = dict(**os.environ)\n': 'dict(**os.environ)',
            'import os\nx = {**os.environ}\n': '{**os.environ}',
            'import os\nx = {**os.environ, "A": "1"}\n': '{**os.environ}',
            'import os\nrun(a, env=os.environ)\n': 'env=os.environ',
            'from os import environ\nx = {**environ}\n': '{**os.environ}',
            'from os import environ\nx = environ.copy()\n':
                'os.environ.copy()',
        }
        for source, form in cases.items():
            with self.subTest(source=source):
                self.assertEqual([f for _n, f in whole_env_copies(source)],
                                 [form])

    def test_what_is_not_a_copy_is_not_counted(self):
        for source in (
                'import os\nx = os.environ.get("A")\n',
                'import os\nx = os.environ["A"]\n',
                'import os\nbuild(kind, os.environ, {})\n',
                'import os\nx = {**other, "A": os.environ.get("A")}\n',
                'import os\nrun(a, env=env)\n',
                'import os\nx = dict(given)\n',
                'import os\nx = "{**os.environ}"\n',
        ):
            with self.subTest(source=source):
                self.assertEqual(whole_env_copies(source), [])

    def test_a_count_above_its_line_fails_with_the_fix_and_the_lines(self):
        found = {'grew.py': [(3, '{**os.environ}'), (9, 'dict(os.environ)')],
                 'same.py': [(1, 'env=os.environ')],
                 'new.py': [(5, 'os.environ.copy()')]}
        over, under = compare(found, {'grew.py': 1, 'same.py': 1,
                                      'shrank.py': 2})
        self.assertEqual(len(over), 2)
        self.assertIn('fleetd/grew.py: 2', over[0])
        self.assertIn('line 3 {**os.environ}', over[0])
        self.assertIn('helper.environ_with', over[0])
        self.assertIn('fleetd/new.py: 1', over[1])
        self.assertEqual(len(under), 1)
        self.assertIn('shrank.py', under[0])


if __name__ == '__main__':
    unittest.main()
