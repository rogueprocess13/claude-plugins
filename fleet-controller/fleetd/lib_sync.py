"""
Shared-scripts freshness check for fleetd (installed-root-resolution, A4.2).

A plugin updated while fleetd runs fires no SessionStart hook, so the scripts
in ~/.claude/skills can stay at the old version. Once per cycle, before the
detection scan, fleetd runs the same check every bash entry point runs:

    bash <own root>/lib/lib-sync-check.sh entry <own root>/fleetd/__main__.py

Rules
  two-user  Nothing is started in a two-user deployment
            (`helper.two_user`, from the deployment file only): the synced
            folder is in the worker's home, and control neither runs a
            script from there nor writes one into it. The worker's copy
            comes from the image and from the worker's own sessions
            (two-user-split P7).
  inert     Nothing is started unless fleetd's own folder is under
            ~/.claude/plugins/cache. A source checkout (a developer, the test
            suite) never touches ~/.claude/skills. The bash side applies the
            same rule again to the file it is given.
  bounded   One call, DEFAULT_TIMEOUT_SECS at most. On a timeout the whole
            process group is killed.
  fail-open check() never raises. Every failure is a value the caller logs.

Stdlib only.
"""

import os
import signal
import subprocess
from pathlib import Path

from fleetd import helper as _helper
from fleetd import spawn_backend

DEFAULT_TIMEOUT_SECS = 10.0

_OWN_ROOT = Path(__file__).resolve().parent.parent


def _under(path, parent):
    try:
        Path(path).resolve().relative_to(Path(parent).resolve())
        return True
    except (ValueError, OSError, RuntimeError):
        return False


def is_installed_root(root, home=None):
    """True when `root` is a folder under <home>/.claude/plugins/cache."""
    home = home if home is not None else os.environ.get('HOME', '')
    if not home:
        return False
    return _under(root, Path(home) / '.claude' / 'plugins' / 'cache')


def parse_report(text):
    """`LIB_SYNC|plugin|state|stamp|installed` lines -> list of 4-tuples."""
    rows = []
    for line in (text or '').splitlines():
        parts = line.strip().split('|')
        if len(parts) >= 5 and parts[0] == 'LIB_SYNC':
            rows.append((parts[1], parts[2], parts[3], parts[4]))
    return rows


def check(root=None, timeout=DEFAULT_TIMEOUT_SECS, home=None, env=None):
    """Run the check once. Returns (status, rows, detail), never raises.

    status: 'two-user' a two-user deployment; nothing was started
            'inert'   own root is not an installed copy; nothing was started
            'off'     TICKET_LIB_SYNC_CHECK=off
            'missing' this version ships no lib/lib-sync-check.sh
            'ok'      the check ran; rows hold one tuple per plugin
            'timeout' killed after `timeout` seconds
            'error'   could not start, or a non-zero exit; detail says why
    """
    try:
        return _check(root, timeout, home, env)
    except Exception as exc:  # noqa: BLE001 - fail open on every path
        return ('error', [], f'{type(exc).__name__}: {exc}')


def _check(root, timeout, home, env):
    if _helper.two_user():
        return ('two-user', [], '')
    root = Path(root) if root is not None else _OWN_ROOT
    env = _helper.environ_with() if env is None else dict(env)
    if home is not None:
        env['HOME'] = str(home)
    if env.get('TICKET_LIB_SYNC_CHECK') == 'off':
        return ('off', [], '')
    if not is_installed_root(root, env.get('HOME', '')):
        return ('inert', [], '')
    script = root / 'lib' / 'lib-sync-check.sh'
    if not script.is_file():
        return ('missing', [], str(script))
    caller = root / 'fleetd' / '__main__.py'
    try:
        proc = _helper.run_helper_group(
            'lib-sync-check',
            lambda child_env: subprocess.Popen(
                ['bash', str(script), 'entry', str(caller)],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL, env=child_env, text=True,
                start_new_session=True),
            # The check keeps the home copy in step, also with
            # `FLEET_SCRIPT_ROOT` set: workers run the home copy (control
            # reads the root since 0.101.0), so the check's subject is not
            # the root and its environment is the same in both layouts. It
            # ends when workers are a second Linux user.
            env, apply_root=False)
    except OSError as exc:
        return ('error', [], f'{type(exc).__name__}: {exc}')
    try:
        out, _ = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        spawn_backend.kill_group(proc.pid, signal.SIGKILL)
        try:
            proc.communicate(timeout=2)
        except Exception:  # noqa: BLE001
            pass
        return ('timeout', [], f'no answer in {timeout:g}s')
    if proc.returncode != 0:
        return ('error', [], f'exit {proc.returncode}')
    return ('ok', parse_report(out), '')
