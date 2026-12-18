"""Plain reads left in fleetd: each one has a word that says why, and the
count only goes down (two-user-split, slice P3c).

In a two-user deployment fleetd and its sidecars must read a file a worker
can write through `fleetd/worker_file.py`: opened once, no link followed, a
regular file only, a size limit. `open(path)`, `read_text` and the rest go by
name and have none of that. This test counts them per function in
fleetd/*.py (all but `worker_file.py`, the reader itself) against
`fixtures/worker-zone/plain-reads.tsv`.

Counted: `open` in a read mode and `os.open`, `read_text`, `read_bytes`,
`is_file`, `exists`, `lexists`, `getsize`, `getmtime`, `stat`. The text of a
call does not say which file it reads, so control's own files are counted
too. Not seen: a read inside a helper process, `glob` and `iterdir` (names
only), and a path handed to a library.

The third column starts with one word:

- `control`: the file is not a worker's to write (control's own state, a
  plugin's file, `/proc`, a setting of the operator);
- `one-user`: reached with no deployment file only, or with the checked read
  beside it for two users;
- `checked`: the call itself refuses a link and judges the open file.

A new or higher row needs `# allow-growth: <reason>` directly above it,
judged against `WORKER_ZONE_WRITES_BASE` (default `origin/main`) as in
`test_worker_zone_writes.py`, whose rules this test uses.

Run:    python3 -m pytest fleet-controller/fleetd/tests/test_worker_plain_reads.py -v
Counts: python3 fleet-controller/fleetd/tests/test_worker_plain_reads.py --counts
Sites:  the same with --lines
"""
import ast
import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd.tests import test_worker_zone_writes as writes  # noqa: E402

FLEETD = Path(__file__).resolve().parent.parent
REL = 'fleet-controller/fleetd/tests/fixtures/worker-zone/plain-reads.tsv'
BASELINE = writes.REPO / REL
WORDS = ('control', 'one-user', 'checked')
CALLS = {'read_text', 'read_bytes', 'is_file', 'exists', 'lexists',
         'getsize', 'getmtime', 'stat'}


def _is_read(node):
    func = node.func
    if isinstance(func, ast.Name):
        return func.id == 'open' and not writes._writes(writes._mode(node, 1))
    if not isinstance(func, ast.Attribute):
        return False
    if func.attr != 'open':
        return func.attr in CALLS
    owner = func.value.id if isinstance(func.value, ast.Name) else ''
    if owner == 'os':
        return not any(isinstance(part, ast.Attribute)
                       and part.attr in ('O_WRONLY', 'O_CREAT')
                       for arg in node.args[1:] for part in ast.walk(arg))
    # `Path.open`; a function of that name in a module is no file read.
    return bool(node.args or node.keywords) and not writes._writes(
        writes._mode(node, 0))


def reads(source):
    """[(function, line)] of each plain read in a module."""
    hits = []

    def walk(node, name):
        for child in ast.iter_child_nodes(node):
            inner = name
            if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)):
                inner = child.name
            if isinstance(child, ast.Call) and _is_read(child):
                hits.append((name or '(module)', child.lineno))
            walk(child, inner)

    walk(ast.parse(source), '')
    return hits


def sites():
    """{'module.py:function': [line]}"""
    found = {}
    for path in sorted(FLEETD.glob('*.py')):
        if path.name != writes.WRITER:
            for name, line in reads(path.read_text()):
                found.setdefault(f'{path.name}:{name}', []).append(line)
    return found


def base_copy():
    ref = os.environ.get('WORKER_ZONE_WRITES_BASE') or 'origin/main'
    try:
        got = subprocess.run(
            ['git', '-C', str(writes.REPO), 'show', f'{ref}:{REL}'],
            capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return got.stdout if got.returncode == 0 else None


class Repository(unittest.TestCase):

    def test_the_counts_are_the_baseline(self):
        counts = {name: len(lines) for name, lines in sites().items()}
        findings = [text.replace('plain writes', 'plain reads').split(
            '. Write into')[0] for text in writes.check(
                counts, BASELINE.read_text(), base_copy(),
                base_is_head=writes.base_is_head())]
        if findings:
            self.fail('\n'.join(findings) + '\nRead a file a worker can '
                      'write through fleetd/worker_file.py. See the header '
                      'of this test.')

    def test_each_row_has_its_word(self):
        for line in BASELINE.read_text().splitlines():
            if line and not line.startswith('#'):
                self.assertIn(line.split('\t')[2].split(':')[0], WORDS, line)


class Scan(unittest.TestCase):

    def test_each_form_is_counted(self):
        for text in ('open(p)', "open(p, 'rb')", 'os.open(p, os.O_RDONLY)',
                     'p.read_text()', 'p.read_bytes()', 'p.is_file()',
                     'os.path.exists(p)', 'os.path.getsize(p)', 'p.stat()',
                     "p.open('r')"):
            self.assertEqual(reads(f'def f():\n    {text}\n'), [('f', 2)],
                             text)

    def test_other_calls_are_not(self):
        for text in ("open(p, 'w')", "p.open('a')", 'store.open()',
                     'os.open(p, os.O_WRONLY)', 'worker_file.read_text_path(p)',
                     'os.fstat(fd)'):
            self.assertEqual(reads(text), [], text)


if __name__ == '__main__':
    if sys.argv[1:] == ['--counts']:
        for key, found in sorted(sites().items()):
            print(f'{key}\t{len(found)}')
    elif sys.argv[1:] == ['--lines']:
        for key, found in sorted(sites().items()):
            print(key, *found)
    else:
        unittest.main()
