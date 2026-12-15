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
3. A `subprocess` call that makes its own session or runs code in the child
   (`start_new_session=True`, `preexec_fn=`) is a process-group decision. The
   sites that have one today are listed by module in `SESSION_HELPERS`; a new
   one fails.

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
    'fork', 'forkpty', 'system', 'popen', 'setsid', 'setpgid', 'setpgrp',
    'tcsetpgrp', 'kill', 'killpg', 'wait', 'wait3', 'wait4', 'waitid',
    'waitpid', 'pidfd_open',
}
# Modules that start or steer processes by another road.
FORBIDDEN_MODULES = {'ctypes', 'multiprocessing', 'pty', '_posixsubprocess'}
FORBIDDEN_DOTTED = {'asyncio.subprocess'}
SESSION_KEYWORDS = {'start_new_session', 'preexec_fn'}

# module -> how many `subprocess` calls there make their own session. Both
# are helper runners that kill the helper's group on a timeout, through
# `spawn_backend.kill_group`. A new site fails; a helper's process handling
# belongs to a later phase.
SESSION_HELPERS = {'router_step.py': 1, 'lib_sync.py': 1}
OS_PREFIXES = ('exec', 'spawn', 'posix_spawn')
SIGNAL_EXACT = {'pidfd_send_signal', 'pthread_kill', 'raise_signal'}
SUBPROCESS_CALLS = {
    'run', 'Popen', 'call', 'check_call', 'check_output', 'getoutput',
    'getstatusoutput',
}

# module -> primitives it may still hold until its slice moves them. Empty:
# the move is done. Do not add to it; put the call in the backend.
PENDING = {}

# The one module outside the backend that may use `ctypes`, for one system
# call that opens a folder (two-user-split, slice P3). It starts, signals and
# waits for nothing.
OPENAT2 = 'openat2.py'


def _os_forbidden(name):
    return name in OS_EXACT or name.startswith(OS_PREFIXES)


def _forbidden_import(name):
    """The finding for an imported module name, or None."""
    top = name.split('.')[0]
    if top in FORBIDDEN_MODULES:
        return f'import {top}'
    for dotted in FORBIDDEN_DOTTED:
        if name == dotted or name.startswith(dotted + '.'):
            return f'import {dotted}'
    return None


def _session_keyword(call):
    """True when a call asks for its own session or a child-side hook.
    `start_new_session=False` and `preexec_fn=None` ask for nothing."""
    for kw in call.keywords:
        if kw.arg not in SESSION_KEYWORDS:
            continue
        if isinstance(kw.value, ast.Constant) and kw.value.value in (
                False, None):
            continue
        return True
    return False


def scan(source):
    """Return (primitives, subprocess_count, session_count) for one module.

    `primitives` is a sorted list of names such as 'os.fork', 'import ctypes'.
    `session_count` is the number of `subprocess` calls that make their own
    session or pass `preexec_fn`.
    """
    tree = ast.parse(source)
    os_names, signal_names, sub_names = set(), set(), set()
    sub_funcs = set()
    found = []
    sub_count = 0
    session_count = 0
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                top = alias.name.split('.')[0]
                bound = alias.asname or top
                hit = _forbidden_import(alias.name)
                if hit:
                    found.append(hit)
                elif alias.name == 'os':
                    os_names.add(bound)
                elif alias.name == 'signal':
                    signal_names.add(bound)
                elif alias.name == 'subprocess':
                    sub_names.add(bound)
        elif isinstance(node, ast.ImportFrom):
            mod = node.module or ''
            hit = _forbidden_import(mod)
            if hit:
                found.append(hit)
            for alias in node.names:
                if mod == 'os' and alias.name == '*':
                    found.append('from os import *')
                elif mod == 'os' and _os_forbidden(alias.name):
                    found.append(f'os.{alias.name}')
                elif mod == 'signal' and alias.name in SIGNAL_EXACT:
                    found.append(f'signal.{alias.name}')
                elif mod == 'subprocess' and alias.name in SUBPROCESS_CALLS:
                    sub_count += 1
                    sub_funcs.add(alias.asname or alias.name)
                elif mod == 'asyncio' and alias.name == 'subprocess':
                    found.append('import asyncio.subprocess')
    for node in ast.walk(tree):
        if isinstance(node, ast.Call):
            func = node.func
            # getattr(os, 'fork'): the name is a literal, so it can be read.
            if (isinstance(func, ast.Name) and func.id == 'getattr'
                    and len(node.args) >= 2
                    and isinstance(node.args[0], ast.Name)
                    and node.args[0].id in os_names
                    and isinstance(node.args[1], ast.Constant)
                    and isinstance(node.args[1].value, str)
                    and _os_forbidden(node.args[1].value)):
                found.append(f'os.{node.args[1].value}')
            is_sub = ((isinstance(func, ast.Attribute)
                       and isinstance(func.value, ast.Name)
                       and func.value.id in sub_names
                       and func.attr in SUBPROCESS_CALLS)
                      or (isinstance(func, ast.Name)
                          and func.id in sub_funcs))
            if is_sub and _session_keyword(node):
                session_count += 1
        if not isinstance(node, ast.Attribute):
            continue
        # <anything>.os.<primitive>: the os module reached through another
        # module's attribute.
        if (isinstance(node.value, ast.Attribute) and node.value.attr == 'os'
                and _os_forbidden(node.attr)):
            found.append(f'os.{node.attr}')
            continue
        if not isinstance(node.value, ast.Name):
            continue
        base = node.value.id
        if base in os_names and _os_forbidden(node.attr):
            found.append(f'os.{node.attr}')
        elif base in signal_names and node.attr in SIGNAL_EXACT:
            found.append(f'signal.{node.attr}')
        elif base in sub_names and node.attr in SUBPROCESS_CALLS:
            sub_count += 1
    return sorted(found), sub_count, session_count


def compare_baseline(counts, baseline):
    """(over, under): messages for modules above and below their line.
    `counts` and `baseline` are {module: number}; no line means zero."""
    over, under = [], []
    for module in sorted(counts):
        count, line = counts[module], baseline.get(module, 0)
        if count > line:
            over.append(f'{module}: {count} subprocess uses, baseline '
                        f'{line}. A new helper process needs a reason; '
                        f'see docs/control-trust-debt.md')
        elif count < line:
            under.append(f'{module}: {count} subprocess uses, baseline '
                         f'{line}; lower the line')
    return over, under


def scan_tree():
    """{module name: (set of primitives, subprocess count, session count)}
    for fleetd/*.py."""
    out = {}
    for path in sorted(FLEETD.glob('*.py')):
        prims, subs, sessions = scan(path.read_text())
        out[path.name] = (set(prims), subs, sessions)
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
        self.assertEqual(scan(src), ([], 0, 0))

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
        everything = set().union(*(v[0] for v in tree.values()))
        # The backend forks. A scan that finds no fork there is a scan that
        # sees nothing.
        self.assertIn('os.fork', tree[BACKEND][0])
        self.assertIn('os.execvpe', tree[BACKEND][0])
        self.assertIn('os.kill', everything)

    def test_other_process_modules_are_seen(self):
        for src, want in (
                ('import multiprocessing\n', 'import multiprocessing'),
                ('from multiprocessing import Process\n',
                 'import multiprocessing'),
                ('import pty\n', 'import pty'),
                ('import _posixsubprocess\n', 'import _posixsubprocess'),
                ('import asyncio.subprocess\n', 'import asyncio.subprocess'),
                ('from asyncio import subprocess\n',
                 'import asyncio.subprocess'),
                ('from asyncio.subprocess import PIPE\n',
                 'import asyncio.subprocess')):
            with self.subTest(src=src):
                self.assertEqual(scan(src)[0], [want])
        self.assertEqual(scan('import asyncio\n')[0], [])

    def test_star_import_from_os_is_seen(self):
        self.assertEqual(scan('from os import *\nfork()\n')[0],
                         ['from os import *'])

    def test_os_reached_through_another_module_is_seen(self):
        src = 'from fleetd import store\nstore.os.killpg(1, 9)\n'
        self.assertEqual(scan(src)[0], ['os.killpg'])
        self.assertEqual(scan('import a\na.b.os.fork()\n')[0], ['os.fork'])
        self.assertEqual(scan('import a\na.os.getpid()\n')[0], [])

    def test_getattr_with_a_literal_name_is_seen(self):
        self.assertEqual(scan('import os\ngetattr(os, "fork")()\n')[0],
                         ['os.fork'])
        self.assertEqual(scan('import os\ngetattr(os, "getpid")()\n')[0],
                         [])

    def test_group_and_terminal_calls_are_seen(self):
        src = 'import os\nos.setpgrp()\nos.tcsetpgrp(0, 1)\n'
        self.assertEqual(scan(src)[0], ['os.setpgrp', 'os.tcsetpgrp'])

    def test_a_subprocess_with_its_own_session_is_counted(self):
        for src, want in (
                ('import subprocess\n'
                 'subprocess.run(["true"], start_new_session=True)\n', 1),
                ('import subprocess as sp\n'
                 'sp.Popen(["true"], preexec_fn=lambda: None)\n', 1),
                ('from subprocess import Popen\n'
                 'Popen(["true"], start_new_session=True)\n', 1),
                ('import subprocess\n'
                 'subprocess.run(["true"], start_new_session=False,\n'
                 '               preexec_fn=None)\n', 0),
                ('import subprocess\nsubprocess.run(["true"])\n', 0)):
            with self.subTest(src=src):
                self.assertEqual(scan(src)[2], want)


class WorkerPrimitives(unittest.TestCase):

    def test_no_primitive_outside_the_backend(self):
        problems = []
        for module, (prims, _, _) in scan_tree().items():
            if module == BACKEND:
                continue
            extra = set(prims) - PENDING.get(module, set())
            if module == OPENAT2:
                extra -= {'import ctypes'}
            if extra:
                problems.append(
                    f'{module}: {", ".join(sorted(extra))} — worker process '
                    f'primitives belong in fleetd/{BACKEND}')
        self.assertEqual(problems, [])

    def test_the_openat2_module_makes_one_call_only(self):
        source = (FLEETD / OPENAT2).read_text()
        self.assertEqual(scan(source)[0], ['import ctypes'])
        calls = [node for node in ast.walk(ast.parse(source))
                 if isinstance(node, ast.Attribute)
                 and isinstance(node.value, ast.Call)
                 and getattr(node.value.func, 'attr', '') == 'CDLL']
        self.assertEqual([node.attr for node in calls], ['syscall'])
        numbers = [node for node in ast.walk(ast.parse(source))
                   if isinstance(node, ast.Assign)
                   and getattr(node.targets[0], 'id', '').startswith('SYS_')]
        self.assertEqual([(n.targets[0].id, n.value.value) for n in numbers],
                         [('SYS_OPENAT2', 437)])

    def test_pending_list_has_no_stale_entry(self):
        tree = scan_tree()
        stale = []
        for module, allowed in PENDING.items():
            used = tree.get(module, (set(), 0, 0))[0]
            gone = allowed - used
            if gone:
                stale.append(f'{module}: {", ".join(sorted(gone))} is no '
                             f'longer used; remove it from PENDING')
        self.assertEqual(stale, [])


class SubprocessBaseline(unittest.TestCase):

    def test_no_module_is_above_its_line(self):
        counts = {module: v[1] for module, v in scan_tree().items()}
        over, under = compare_baseline(counts, read_baseline())
        for note in under:
            print(f'NOTE subprocess baseline: {note}', file=sys.stderr)
        self.assertEqual(over, [])

    def test_baseline_names_only_real_modules(self):
        names = {p.name for p in FLEETD.glob('*.py')}
        self.assertEqual(sorted(set(read_baseline()) - names), [])

    def test_above_fails_and_below_passes(self):
        # The real comparison, on a made-up tree.
        counts = {'grew.py': 3, 'same.py': 2, 'shrank.py': 1, 'new.py': 1,
                  'none.py': 0}
        baseline = {'grew.py': 2, 'same.py': 2, 'shrank.py': 4}
        over, under = compare_baseline(counts, baseline)
        self.assertEqual([m.split(':')[0] for m in over],
                         ['grew.py', 'new.py'])
        self.assertEqual([m.split(':')[0] for m in under], ['shrank.py'])


class SessionHelpers(unittest.TestCase):

    def test_no_new_subprocess_makes_its_own_session(self):
        problems = []
        for module, (_, _, sessions) in scan_tree().items():
            if module == BACKEND:
                continue
            allowed = SESSION_HELPERS.get(module, 0)
            if sessions > allowed:
                problems.append(
                    f'{module}: {sessions} subprocess call(s) with '
                    f'start_new_session or preexec_fn, {allowed} allowed. '
                    f'A process group decision belongs in fleetd/{BACKEND}')
        self.assertEqual(problems, [])

    def test_the_allowed_list_has_no_stale_entry(self):
        tree = scan_tree()
        stale = [f'{module}: {allowed} allowed, '
                 f'{tree.get(module, (set(), 0, 0))[2]} found'
                 for module, allowed in SESSION_HELPERS.items()
                 if tree.get(module, (set(), 0, 0))[2] != allowed]
        self.assertEqual(stale, [])


if __name__ == '__main__':
    unittest.main()
