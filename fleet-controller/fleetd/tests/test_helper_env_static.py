"""fleetd's whole environment is copied in two modules only.

`fleetd/helper.py` and `fleetd/worker_env.py` build the environment of a
process fleetd starts. A copy of all of `os.environ` anywhere else in
`fleetd/*.py` is a second builder: a later narrowing of the helper
environment would not reach it. These forms are counted (AST, no import of
the scanned modules):

    os.environ.copy()             dict(os.environ)  dict(**os.environ)
    dict(os.environ.items())      {**os.environ, ...}
    os.environ | {...}            {...} | os.environ      x |= os.environ
    {k: v for k, v in os.environ.items()}   (a comprehension over it)
    copy.copy(os.environ)         copy.deepcopy(os.environ)
    x.update(os.environ)          x.update(**os.environ)
    env=os.environ                (a keyword of any call)
    os.environ handed to a process start, by position or keyword:
        subprocess.*, os.exec*e, os.spawn*e, os.posix_spawn[p]

`os` may be imported under another name (`import os as o`), and `environ`
from it (`from os import environ [as e]`); so may `copy` and `subprocess`
and their functions. A bare name `environ` counts only when the module
imported it from `os`, so a parameter that is merely called `environ` is
not counted.

The sites that exist today are in
`fixtures/helper-env/whole-env-baseline.tsv`, a count per module. The file
only shrinks: a count above its line fails, and a count below its line
fails too, with "lower the baseline line", so the line is lowered in the
change that removes the copy.

How to fix a failure: ask `helper.environ_with({...})` for fleetd's
environment plus the names the site sets, or give the helper no `env` at
all when it sets none.

What this cannot see:
  - the environment under another variable (`e = os.environ`, then
    `dict(e)` or `run(..., env=e)`), or reached through `getattr`,
    `vars(os)`, `os.__dict__` or `sys.modules`;
  - a copy made name by name (a loop over `os.environ` that fills a dict,
    `os.environ.items()` handed to a helper function);
  - `os.environ` handed to a function of fleetd as a plain argument (the
    builders take it that way), which may copy it there;
  - a process started with no `env` at all, which inherits everything.
    That is the default this rule leaves alone.

Out of scope, on purpose: reading single names (`os.environ.get`). This
keeps honest code in one place. It is not a security control: fleetd, its
helpers and its workers are one Linux user.
"""
import ast
import re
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

_OS_START = re.compile(r'^(exec[lv]p?e|spawn[lv]p?e|posix_spawnp?)$')


class _Names:
    """What a module calls `os`, `os.environ`, `copy` and `subprocess`."""

    def __init__(self, tree):
        self.os, self.environ = set(), set()
        self.copy, self.copy_funcs = set(), set()
        self.sub, self.sub_funcs = set(), set()
        self.os_funcs = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for a in node.names:
                    name = a.asname or a.name.split('.')[0]
                    if a.name == 'os':
                        self.os.add(name)
                    elif a.name == 'copy':
                        self.copy.add(name)
                    elif a.name == 'subprocess':
                        self.sub.add(name)
            elif isinstance(node, ast.ImportFrom) and node.level == 0:
                for a in node.names:
                    name = a.asname or a.name
                    if node.module == 'os' and a.name == 'environ':
                        self.environ.add(name)
                    elif node.module == 'os' and _OS_START.match(a.name):
                        self.os_funcs.add(name)
                    elif node.module == 'copy' and a.name in (
                            'copy', 'deepcopy'):
                        self.copy_funcs.add(name)
                    elif node.module == 'subprocess':
                        self.sub_funcs.add(name)

    def is_environ(self, node):
        if isinstance(node, ast.Attribute):
            return (node.attr == 'environ'
                    and isinstance(node.value, ast.Name)
                    and node.value.id in self.os)
        return isinstance(node, ast.Name) and node.id in self.environ

    def is_items(self, node):
        """`os.environ.items()`."""
        return (isinstance(node, ast.Call)
                and isinstance(node.func, ast.Attribute)
                and node.func.attr == 'items'
                and self.is_environ(node.func.value))

    def is_process_start(self, func):
        if isinstance(func, ast.Name):
            return func.id in self.sub_funcs or func.id in self.os_funcs
        if isinstance(func, ast.Attribute) and isinstance(func.value,
                                                          ast.Name):
            if func.value.id in self.sub:
                return True
            return (func.value.id in self.os
                    and bool(_OS_START.match(func.attr)))
        return False

    def is_copy_call(self, func):
        if isinstance(func, ast.Name):
            return func.id in self.copy_funcs
        return (isinstance(func, ast.Attribute)
                and func.attr in ('copy', 'deepcopy')
                and isinstance(func.value, ast.Name)
                and func.value.id in self.copy)


def whole_env_copies(source):
    """[(line, form)] for every whole-environment copy in `source`. Each
    use of the environment is counted once, under the first form that
    matches it."""
    tree = ast.parse(source)
    names = _Names(tree)
    found = {}

    def add(env_node, form):
        found.setdefault((env_node.lineno, env_node.col_offset), form)

    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            func = node.func
            if (isinstance(func, ast.Attribute) and func.attr == 'copy'
                    and names.is_environ(func.value)):
                add(func.value, 'os.environ.copy()')
            if isinstance(func, ast.Name) and func.id == 'dict':
                for arg in node.args:
                    if names.is_environ(arg):
                        add(arg, 'dict(os.environ)')
                    elif names.is_items(arg):
                        add(arg.func.value, 'dict(os.environ.items())')
                for kw in node.keywords:
                    if kw.arg is None and names.is_environ(kw.value):
                        add(kw.value, 'dict(**os.environ)')
            if names.is_copy_call(func):
                for arg in node.args:
                    if names.is_environ(arg):
                        add(arg, 'copy.copy(os.environ)')
            if isinstance(func, ast.Attribute) and func.attr == 'update':
                for arg in node.args:
                    if names.is_environ(arg):
                        add(arg, 'x.update(os.environ)')
                for kw in node.keywords:
                    if kw.arg is None and names.is_environ(kw.value):
                        add(kw.value, 'x.update(os.environ)')
            for kw in node.keywords:
                if kw.arg == 'env' and names.is_environ(kw.value):
                    add(kw.value, 'env=os.environ')
            if names.is_process_start(func):
                for arg in list(node.args) + [k.value for k in
                                              node.keywords]:
                    if names.is_environ(arg):
                        add(arg, 'os.environ to a process start')
        elif isinstance(node, ast.Dict):
            for key, value in zip(node.keys, node.values):
                if key is None and names.is_environ(value):
                    add(value, '{**os.environ}')
        elif isinstance(node, ast.BinOp) and isinstance(node.op, ast.BitOr):
            for side in (node.left, node.right):
                if names.is_environ(side):
                    add(side, 'os.environ | {...}')
        elif isinstance(node, ast.AugAssign) and isinstance(node.op,
                                                            ast.BitOr):
            if names.is_environ(node.value):
                add(node.value, 'x |= os.environ')
        elif isinstance(node, ast.DictComp):
            for gen in node.generators:
                if names.is_environ(gen.iter):
                    add(gen.iter, 'a comprehension over os.environ')
                elif names.is_items(gen.iter):
                    add(gen.iter.func.value,
                        'a comprehension over os.environ')
    return sorted((line, form) for (line, _col), form in found.items())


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
    """(over, under): messages for modules above and below their line.
    Both fail: the baseline only shrinks, in the change that removes the
    copy."""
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
                f'baseline {line}: lower the baseline line in '
                f'fleetd/{BASELINE.relative_to(FLEETD)} to {len(sites)}'
                + (' (remove the line)' if not sites else ''))
    return over, under


class WholeEnvironmentCopies(unittest.TestCase):
    def test_no_module_is_above_its_line(self):
        over, _under = compare(scan(), read_baseline())
        self.assertEqual(over, [], '\n' + '\n'.join(over))

    def test_no_module_is_below_its_line(self):
        _over, under = compare(scan(), read_baseline())
        self.assertEqual(
            under, [],
            '\nthe baseline only shrinks, and it shrinks in the change '
            'that removes the copy:\n' + '\n'.join(under))

    def test_the_baseline_names_only_real_modules_and_no_builder(self):
        names = {p.name for p in FLEETD.glob('*.py')}
        baseline = read_baseline()
        self.assertEqual(sorted(set(baseline) - names), [])
        self.assertEqual([m for m in BUILDERS if m in baseline], [])
        self.assertTrue(all(count > 0 for count in baseline.values()))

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
        o = 'import os\n'
        cases = {
            o + 'x = os.environ.copy()\n': 'os.environ.copy()',
            o + 'x = dict(os.environ)\n': 'dict(os.environ)',
            o + 'x = dict(os.environ, A="1")\n': 'dict(os.environ)',
            o + 'x = dict(**os.environ)\n': 'dict(**os.environ)',
            o + 'x = dict(os.environ.items())\n':
                'dict(os.environ.items())',
            o + 'x = {**os.environ}\n': '{**os.environ}',
            o + 'x = {**os.environ, "A": "1"}\n': '{**os.environ}',
            o + 'x = os.environ | {"A": "1"}\n': 'os.environ | {...}',
            o + 'x = {"A": "1"} | os.environ\n': 'os.environ | {...}',
            o + 'x = {}\nx |= os.environ\n': 'x |= os.environ',
            o + 'x = {k: v for k, v in os.environ.items()}\n':
                'a comprehension over os.environ',
            o + 'x = {k: os.environ[k] for k in os.environ}\n':
                'a comprehension over os.environ',
            o + 'import copy\nx = copy.copy(os.environ)\n':
                'copy.copy(os.environ)',
            o + 'import copy\nx = copy.deepcopy(os.environ)\n':
                'copy.copy(os.environ)',
            o + 'import copy as c\nx = c.deepcopy(os.environ)\n':
                'copy.copy(os.environ)',
            o + 'from copy import deepcopy as d\nx = d(os.environ)\n':
                'copy.copy(os.environ)',
            o + 'x = {}\nx.update(os.environ)\n': 'x.update(os.environ)',
            o + 'x = {}\nx.update(**os.environ)\n': 'x.update(os.environ)',
            o + 'run(a, env=os.environ)\n': 'env=os.environ',
            o + 'import subprocess\nsubprocess.run(a, env=os.environ)\n':
                'env=os.environ',
            o + 'import subprocess\nsubprocess.Popen(a, 0, None, None, '
                'None, None, None, True, False, None, os.environ)\n':
                'os.environ to a process start',
            o + 'import subprocess as sp\nsp.run(a, None, os.environ)\n':
                'os.environ to a process start',
            o + 'from subprocess import run as r\nr(a, None, os.environ)\n':
                'os.environ to a process start',
            o + 'os.execve(p, a, os.environ)\n':
                'os.environ to a process start',
            o + 'os.execvpe(p, a, os.environ)\n':
                'os.environ to a process start',
            o + 'os.execle(p, a, os.environ)\n':
                'os.environ to a process start',
            o + 'os.spawnve(0, p, a, os.environ)\n':
                'os.environ to a process start',
            o + 'os.spawnlpe(0, p, a, os.environ)\n':
                'os.environ to a process start',
            o + 'os.posix_spawn(p, a, os.environ)\n':
                'os.environ to a process start',
            o + 'os.posix_spawnp(p, a, os.environ)\n':
                'os.environ to a process start',
            'from os import execve\nimport os\nexecve(p, a, os.environ)\n':
                'os.environ to a process start',
            # `os` and `environ` under other names.
            'import os as o\nx = {**o.environ}\n': '{**os.environ}',
            'import os as o\nx = dict(o.environ)\n': 'dict(os.environ)',
            'import os as o\nrun(a, env=o.environ)\n': 'env=os.environ',
            'from os import environ\nx = {**environ}\n': '{**os.environ}',
            'from os import environ\nx = environ.copy()\n':
                'os.environ.copy()',
            'from os import environ as e\nx = dict(e)\n':
                'dict(os.environ)',
            'from os import environ as e\nx = e | {}\n':
                'os.environ | {...}',
            'def f():\n    import os as o\n    return o.environ.copy()\n':
                'os.environ.copy()',
        }
        for source, form in cases.items():
            with self.subTest(source=source):
                self.assertEqual([f for _n, f in whole_env_copies(source)],
                                 [form])

    def test_each_use_is_counted_once(self):
        source = ('import os\nimport subprocess\n'
                  'subprocess.run(a, env=os.environ)\n'
                  'x = dict(os.environ.items())\n'
                  'y = {**os.environ, **os.environ}\n')
        self.assertEqual([n for n, _f in whole_env_copies(source)],
                         [3, 4, 5, 5])

    def test_what_is_not_a_copy_is_not_counted(self):
        for source in (
                'import os\nx = os.environ.get("A")\n',
                'import os\nx = os.environ["A"]\n',
                'import os\nbuild(kind, os.environ, {})\n',
                'import os\nx = {**other, "A": os.environ.get("A")}\n',
                'import os\nrun(a, env=env)\n',
                'import os\nx = dict(given)\n',
                'import os\nx = "{**os.environ}"\n',
                'import os\nx = a | b\n',
                'import os\nx.update(other)\n',
                'import os\nimport copy\nx = copy.copy(other)\n',
                'import os\nimport subprocess\nsubprocess.run(a)\n',
                'import os\nos.execv(p, a)\n',
                # A parameter that is merely called `environ`.
                'def f(environ):\n    return {**environ}\n',
                'def f(environ=None):\n    return dict(environ or {})\n',
                'def f(environ):\n    return run(a, env=environ)\n',
                # Another object's attribute of the same name.
                'import os\nx = {**request.environ}\n',
        ):
            with self.subTest(source=source):
                self.assertEqual(whole_env_copies(source), [])

    def test_what_it_cannot_see_is_known(self):
        # Stated in the module text. If one of these starts to be found,
        # move it to the forms above.
        for source in (
                'import os\ne = os.environ\nx = dict(e)\n',
                'import os\ne = os.environ\nrun(a, env=e)\n',
                'import os\nx = dict(getattr(os, "environ"))\n',
                'import os\nx = {}\nfor k in os.environ:\n'
                '    x[k] = os.environ[k]\n',
        ):
            with self.subTest(source=source):
                self.assertEqual(whole_env_copies(source), [])

    def test_a_count_off_its_line_fails_either_way(self):
        found = {'grew.py': [(3, '{**os.environ}'), (9, 'dict(os.environ)')],
                 'same.py': [(1, 'env=os.environ')],
                 'new.py': [(5, 'os.environ.copy()')],
                 'less.py': [(2, 'os.environ.copy()')]}
        over, under = compare(found, {'grew.py': 1, 'same.py': 1,
                                      'shrank.py': 2, 'less.py': 3})
        self.assertEqual(len(over), 2)
        self.assertIn('fleetd/grew.py: 2', over[0])
        self.assertIn('line 3 {**os.environ}', over[0])
        self.assertIn('helper.environ_with', over[0])
        self.assertIn('fleetd/new.py: 1', over[1])
        self.assertEqual(len(under), 2)
        self.assertIn('less.py', under[0])
        self.assertIn('lower the baseline line', under[0])
        self.assertIn('to 1', under[0])
        self.assertIn('shrank.py', under[1])
        self.assertIn('(remove the line)', under[1])


if __name__ == '__main__':
    unittest.main()
