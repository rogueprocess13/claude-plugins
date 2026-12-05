"""
fleetd notices that it is behind the installed fleet-controller
(installed-root-resolution, PR B).

A plugin update replaces the folder the install record names. A fleetd that
is already running keeps the code it loaded at start. This module compares
the version fleetd runs with the version the install record names and tells
the supervisor what to do.

Rules
  - Only a fleetd whose own folder is under ~/.claude/plugins/cache compares.
    A source checkout never does.
  - An unreadable install record is "no reading". It is never drift and it
    does not reset a count.
  - Drift counts after two differing reads that name the same installed
    version. The supervisor reads once per cycle, so the reads are one cycle
    apart.
  - FLEETD_VERSION_CHECK: `auto` (default: `exit` when a service manager
    started fleetd, which is read from INVOCATION_ID, else `warn`), `warn`,
    `exit`, `off`. Any other value reads as `auto`.
  - Loop guard: before fleetd exits it writes the version pair to
    <state_dir>/fleetd-version-exit.json. A fleetd that finds the same pair
    there warns and stays up.

Files in the state dir
  fleetd-version.json       {pid, running, installed, action, noticed, at}
                            while drift is confirmed. The dashboard, the
                            monitor and the overseer read it. Removed on a
                            read that finds the versions equal.
  fleetd-version-exit.json  {running, installed, pid, at}: the loop guard.

Stdlib only. Nothing here raises into the caller: `VersionDrift.check` and
every file helper catch their own errors.
"""

import json
import os
from datetime import datetime, timezone

try:
    from fleetd import plugin_root as _plugin_root_mod
except Exception:  # noqa: BLE001 - the check degrades to "no reading"
    _plugin_root_mod = None

PLUGIN = 'fleet-controller'
EXIT_CODE = 75
STATE_FILE = 'fleetd-version.json'
GUARD_FILE = 'fleetd-version-exit.json'
READS_NEEDED = 2
MODES = ('auto', 'warn', 'exit', 'off')

_OWN_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def check_mode(env=None):
    """The flag's value: one of MODES. Unset or unknown reads as `auto`."""
    if env is None:
        value = os.environ.get('FLEETD_VERSION_CHECK', 'auto')
    else:
        value = env.get('FLEETD_VERSION_CHECK') or 'auto'
    return value if value in MODES else 'auto'


def service_manager(env=None):
    """True when a service manager started this process (systemd sets
    INVOCATION_ID for every unit it starts)."""
    env = os.environ if env is None else env
    return bool(env.get('INVOCATION_ID'))


def resolved_action(env=None):
    """`off`, `warn` or `exit`: the flag with `auto` resolved."""
    mode = check_mode(env)
    if mode == 'auto':
        return 'exit' if service_manager(env) else 'warn'
    return mode


def own_version(root=None):
    """The `version` of <root>/.claude-plugin/plugin.json, or ''."""
    root = _OWN_ROOT if root is None else str(root)
    try:
        with open(os.path.join(root, '.claude-plugin', 'plugin.json'),
                  encoding='utf-8') as fh:
            data = json.load(fh)
        return str(data.get('version') or '') if isinstance(data, dict) else ''
    except (OSError, ValueError, TypeError):
        return ''


def under_cache(root=None, home=None):
    """True when `root` is inside <home>/.claude/plugins/cache."""
    root = _OWN_ROOT if root is None else str(root)
    home = os.environ.get('HOME', '') if home is None else str(home)
    if not home or not root:
        return False
    cache = os.path.join(home, '.claude', 'plugins', 'cache')
    for a, b in ((root, cache),
                 (os.path.realpath(root), os.path.realpath(cache))):
        if (a.rstrip('/') + '/').startswith(b.rstrip('/') + '/'):
            return True
    return False


def installed_version(home=None, records=None):
    """The recorded version of fleet-controller, or None for "no reading"
    (no record, an unreadable record, no entry for the plugin)."""
    try:
        if records is None:
            if _plugin_root_mod is None:
                return None
            with open(os.devnull, 'w', encoding='utf-8') as sink:
                recs = _plugin_root_mod.records(home=home, stderr=sink)
        else:
            recs = records()
        if not recs or PLUGIN not in recs:
            return None
        version = recs[PLUGIN][0]
        return str(version) if version else None
    except Exception:  # noqa: BLE001 - an unreadable record is no reading
        return None


def _now():
    return datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def _read_json(path):
    try:
        with open(path, encoding='utf-8') as fh:
            data = json.load(fh)
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def _write_json(path, payload):
    """Temp file in the same folder, then rename. True when written."""
    tmp = f'{path}.tmp.{os.getpid()}'
    try:
        with open(tmp, 'w', encoding='utf-8') as fh:
            json.dump(payload, fh)
            fh.write('\n')
        os.replace(tmp, path)
        return True
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return False


def _remove(path):
    try:
        os.unlink(path)
    except OSError:
        pass


class VersionDrift:
    """One fleetd's view of "am I behind the installed version?".

    `check()` is called once per cycle. It returns one of:
      off        the flag says off
      checkout   fleetd does not run from the plugin cache
      unknown    fleetd's own version could not be read
      unreadable no reading of the install record this cycle
      same       both versions are equal
      pending    a first differing read; not drift yet
      drift      confirmed: `running` and `installed` name the pair
    """

    def __init__(self, state_dir, own_root=None, home=None, env=None,
                 records=None, pid=None):
        self._state_dir = str(state_dir)
        self._own_root = _OWN_ROOT if own_root is None else str(own_root)
        self._home = home
        self._env = env
        self._records = records
        self._pid = os.getpid() if pid is None else pid
        self.running = own_version(self._own_root)
        self.installed = None
        self.status = None
        self._last_seen = None
        self._count = 0

    # ── paths ──────────────────────────────────────────────────────────────

    @property
    def state_path(self):
        return os.path.join(self._state_dir, STATE_FILE)

    @property
    def guard_path(self):
        return os.path.join(self._state_dir, GUARD_FILE)

    # ── the read ───────────────────────────────────────────────────────────

    def check(self):
        try:
            self.status = self._check()
        except Exception:  # noqa: BLE001 - never into the cycle
            self.status = 'unreadable'
        return self.status

    def _check(self):
        if check_mode(self._env) == 'off':
            return 'off'
        if not under_cache(self._own_root, self._home):
            return 'checkout'
        if not self.running:
            return 'unknown'
        seen = installed_version(home=self._home, records=self._records)
        if seen is None:
            return 'unreadable'
        if seen == self.running:
            self._last_seen = None
            self._count = 0
            self.installed = None
            _remove(self.state_path)
            _remove(self.guard_path)
            return 'same'
        if seen == self._last_seen:
            self._count += 1
        else:
            self._last_seen = seen
            self._count = 1
        if self._count < READS_NEEDED:
            self.installed = None
            return 'pending'
        self.installed = seen
        return 'drift'

    # ── what to do about a confirmed drift ─────────────────────────────────

    def guarded(self):
        """True when a fleetd already exited for this version pair."""
        guard = _read_json(self.guard_path)
        return bool(guard and guard.get('running') == self.running
                    and guard.get('installed') == self.installed)

    def managed(self):
        """True when a service manager started this fleetd."""
        return service_manager(self._env)

    def action(self):
        """`warn` or `exit` for the confirmed pair. `exit` becomes `warn`
        when the loop guard holds the same pair."""
        action = resolved_action(self._env)
        if action == 'exit' and self.guarded():
            return 'warn'
        return 'warn' if action != 'exit' else 'exit'

    def noticed(self):
        """True when a notice was already sent for this pair, by this
        process or by an earlier one."""
        state = _read_json(self.state_path)
        return bool(state and state.get('running') == self.running
                    and state.get('installed') == self.installed
                    and state.get('noticed') is True)

    def write_state(self, action, noticed):
        return _write_json(self.state_path, {
            'pid': self._pid, 'running': self.running,
            'installed': self.installed, 'action': action,
            'noticed': bool(noticed), 'at': _now(),
        })

    def write_guard(self):
        return _write_json(self.guard_path, {
            'running': self.running, 'installed': self.installed,
            'pid': self._pid, 'at': _now(),
        })

    def text(self):
        return (f'fleetd runs fleet-controller {self.running}, '
                f'{self.installed} is installed')
