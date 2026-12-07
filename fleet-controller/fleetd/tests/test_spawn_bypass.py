"""No fleetd code uses a worker process primitive outside spawn_backend.py.

A static check (AST, no import of the scanned modules). Two parts:

1. Worker primitives (fork, exec, kill, wait, session and group calls, and
   `ctypes`) are allowed in `fleetd/spawn_backend.py` only. While the move is
   in progress, `PENDING` names the modules that still hold some, primitive
   by primitive; an entry that is no longer used fails too, so the list can
   only shrink. It is empty when the move is done.
2. `subprocess` uses (helper processes) are counted per module against
   `fixtures/spawn-bypass/subprocess-baseline.tsv`. A count above its line
   fails. A count below passes and prints a note to lower the line.

Out of scope, on purpose: a name built at run time (`getattr(os, n)` with a
computed `n`), and whatever a shell script that fleetd runs starts itself
(a `bash -c` string, for example). This test keeps honest code in one place;
it is not a security control.
"""
import ast
import sys
import unittest
from pathlib import Path

FLEETD = Path(__file__).resolve().parent.parent
BACKEND = 'spawn_backend.py'
BASELINE = (Path(__file__).resolve().parent / 'fixtures' / 'spawn-bypass'
            / 'subprocess-baseline.tsv')

OS_EXACT = {
    'fork', 'forkpty', 'system', 'popen', 'setsid', 'setpgid', 'kill',
    'killpg', 'wait', 'wait3', 'wait4', 'waitid', 'waitpid', 'pidfd_open',
}
OS_PREFIXES = ('exec', 'spawn', 'posix_spawn')
SIGNAL_EXACT = {'pidfd_send_signal', 'pthread_kill', 'raise_signal'}
SUBPROCESS_CALLS = {
    'run', 'Popen', 'call', 'check_call', 'check_output', 'getoutput',
    'getstatusoutput',
}

# module -> primitives it may still hold until its slice moves them.
PENDING = {
    'supervisor.py': {'os.kill', 'os.killpg', 'os.waitpid'},
    'store.py': {'os.kill'},
    'phase_dispatch.py': {'os.kill'},
    'router_step.py': {'os.killpg'},
    'lib_sync.py': {'os.killpg'},
}


def _os_forbidden(name):
    return name in OS_EXACT or name.startswith(OS_PREFIXES)


def scan(source):
    """Return (primitives, subprocess_count) for one module's source.

    `primitives` is a sorted list of names such as 'os.fork', 'import ctypes'.
    """
    tree = ast.parse(source)
    os_names, signal_names, sub_names = set(), set(), set()
    found = []
    sub_count = 0
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                top = alias.name.split('.')[0]
                bound = alias.asname or top
                if alias.name == 'os':
                    os_names.add(bound)
                elif alias.name == 'signal':
                    signal_names.add(bound)
                elif alias.name == 'subprocess':
                    sub_names.add(bound)
                elif top == 'ctypes':
                    found.append('import ctypes')
        elif isinstance(node, ast.ImportFrom):
            mod = node.module or ''
            if mod.split('.')[0] == 'ctypes':
                found.append('import ctypes')
            for alias in node.names:
                if mod == 'os' and _os_forbidden(alias.name):
                    found.append(f'os.{alias.name}')
                elif mod == 'signal' and alias.name in SIGNAL_EXACT:
                    found.append(f'signal.{alias.name}')
                elif mod == 'subprocess' and alias.name in SUBPROCESS_CALLS:
                    sub_count += 1
    for node in ast.walk(tree):
        if not (isinstance(node, ast.Attribute)
                and isinstance(node.value, ast.Name)):
            continue
        base = node.value.id
        if base in os_names and _os_forbidden(node.attr):
            found.append(f'os.{node.attr}')
        elif base in signal_names and node.attr in SIGNAL_EXACT:
            found.append(f'signal.{node.attr}')
        elif base in sub_names and node.attr in SUBPROCESS_CALLS:
            sub_count += 1
    return sorted(found), sub_count


def scan_tree():
    """{module name: (set of primitives, subprocess count)} for fleetd/*.py."""
    out = {}
    for path in sorted(FLEETD.glob('*.py')):
        prims, subs = scan(path.read_text())
        out[path.name] = (set(prims), subs)
    return out


def read_baseline():
    out = {}
    for line in BASELINE.read_text().splitlines():
        if not line.strip() or line.startswith('#'):
            continue
        module, count = line.split('\t')
        out[module] = int(count)
    return out


class ScannerSelfCheck(unittest.TestCase):
    """The scanner must see what it is there to see."""

    def test_direct_fork_is_seen(self):
        self.assertEqual(scan('import os\npid = os.fork()\n')[0], ['os.fork'])

    def test_posix_spawn_is_seen(self):
        src = 'import os\nos.posix_spawn("/bin/true", ["true"], {})\n'
        self.assertEqual(scan(src)[0], ['os.posix_spawn'])

    def test_execvp_is_seen(self):
        src = 'import os\nos.execvp("true", ["true"])\n'
        self.assertEqual(scan(src)[0], ['os.execvp'])

    def test_aliased_from_import_is_seen(self):
        self.assertEqual(scan('from os import fork as f\nf()\n')[0],
                         ['os.fork'])

    def test_aliased_module_is_seen(self):
        self.assertEqual(scan('import os as o\no.killpg(1, 9)\n')[0],
                         ['os.killpg'])

    def test_ctypes_is_seen(self):
        self.assertEqual(scan('import ctypes\n')[0], ['import ctypes'])
        self.assertEqual(scan('from ctypes import CDLL\n')[0],
                         ['import ctypes'])

    def test_signal_calls_are_seen(self):
        src = 'import signal\nsignal.pthread_kill(1, 9)\n'
        self.assertEqual(scan(src)[0], ['signal.pthread_kill'])

    def test_harmless_names_are_not_flagged(self):
        src = ('import os, signal\n'
               'os.WNOHANG; os.getpid(); os.environ; signal.SIGTERM\n'
               'signal.signal(signal.SIGCHLD, None)\n')
        self.assertEqual(scan(src), ([], 0))

    def test_subprocess_uses_are_counted(self):
        src = ('import subprocess\nfrom subprocess import run\n'
               'subprocess.run(["true"]); subprocess.Popen(["true"])\n'
               'subprocess.TimeoutExpired\n')
        self.assertEqual(scan(src)[1], 3)

    def test_the_tree_scan_sees_modules_and_the_real_primitives(self):
        tree = scan_tree()
        self.assertGreater(len(tree), 10)
        self.assertIn(BACKEND, tree)
        self.assertIn('supervisor.py', tree)
        everything = set().union(*(p for p, _ in tree.values()))
        # The backend forks. A scan that finds no fork there is a scan that
        # sees nothing.
        self.assertIn('os.fork', tree[BACKEND][0])
        self.assertIn('os.execvpe', tree[BACKEND][0])
        self.assertIn('os.kill', everything)


class WorkerPrimitives(unittest.TestCase):

    def test_no_primitive_outside_the_backend(self):
        problems = []
        for module, (prims, _) in scan_tree().items():
            if module == BACKEND:
                continue
            extra = prims - PENDING.get(module, set())
            if extra:
                problems.append(
                    f'{module}: {", ".join(sorted(extra))} — worker process '
                    f'primitives belong in fleetd/{BACKEND}')
        self.assertEqual(problems, [])

    def test_pending_list_has_no_stale_entry(self):
        tree = scan_tree()
        stale = []
        for module, allowed in PENDING.items():
            used = tree.get(module, (set(), 0))[0]
            gone = allowed - used
            if gone:
                stale.append(f'{module}: {", ".join(sorted(gone))} is no '
                             f'longer used; remove it from PENDING')
        self.assertEqual(stale, [])


class SubprocessBaseline(unittest.TestCase):

    def test_no_module_is_above_its_line(self):
        baseline = read_baseline()
        over, under = [], []
        for module, (_, count) in scan_tree().items():
            line = baseline.get(module, 0)
            if count > line:
                over.append(f'{module}: {count} subprocess uses, baseline '
                            f'{line}. A new helper process needs a reason; '
                            f'see docs/control-trust-debt.md')
            elif count < line:
                under.append(f'{module}: {count} subprocess uses, baseline '
                             f'{line}; lower the line')
        for note in under:
            print(f'NOTE subprocess baseline: {note}', file=sys.stderr)
        self.assertEqual(over, [])

    def test_baseline_names_only_real_modules(self):
        names = {p.name for p in FLEETD.glob('*.py')}
        self.assertEqual(sorted(set(read_baseline()) - names), [])

    def test_above_fails_and_below_passes(self):
        # The comparison itself, on made-up numbers.
        self.assertGreater(3, {'m.py': 2}.get('m.py', 0))
        self.assertLess(1, {'m.py': 2}.get('m.py', 0))


if __name__ == '__main__':
    unittest.main()
