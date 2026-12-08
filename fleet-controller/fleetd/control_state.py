"""
Where fleetd's files live: one resolver for the roots and for the paths of
the kinds that will move (control-state-split).

`fleetd/state_files.tsv` is the catalogue of every state file. This module
is the one place that turns a catalogue kind into a path, for these kinds:

    hook-record    the Stop hook's record of a worker's last message
    stop-file      the pinger and watchdog stop files
    bg-ledger      a worker's ledger of its background processes
    hook-accepted  fleetd's own copy of an accepted hook record
    board-cursor   a board's cursor and its lock
    notify-state   the "already notified" marks of the notifier
    pidfile        fleetd's pidfile

Every other kind keeps its current code and is counted by
`tests/test_state_files_static.py`.

Three roots:

    control root   files only fleetd and its own scripts write
    exchange root  one directory per ticket for the few files a worker and
                   fleetd hand to each other
    log dir        the per-ticket logs, which a worker writes

**Nothing moves in this release.** `LIVE` is False, so the two settings
below are not read and every function returns today's directory: the
control root and the exchange directory are the state directory, the log
dir follows today's rule, and every path is the one built before this
module existed. The branch for a set `FLEET_CONTROL_STATE_DIR` is written
and tested here so both languages agree on it; it is switched on together
with the start-up checks that refuse a half-set configuration.

**This is a layout, not a protection.** fleetd and its workers are one
Linux user, so a worker can write every one of these directories whatever
they are called.

Stdlib only. Bash twin: `_fleet_control_dir` and `_fleet_exchange_dir` in
`lib/fleet-config.sh`; `tests/fixtures/state-files/root-cases.tsv` holds
both to the same rows.
"""

import os
from pathlib import Path

from fleetd import log_dir as _log_dir_mod

CONTROL_SETTING = 'FLEET_CONTROL_STATE_DIR'
EXCHANGE_SETTING = 'FLEET_WORKER_EXCHANGE_DIR'
LOG_SETTING = 'FLEET_PIPELINE_LOG_DIR'

# Whether the two settings are read at all. False in this release: see the
# module docstring. Tests set it to exercise the other branch.
LIVE = False


class ControlStateError(ValueError):
    """A setting that is set cannot be used (not absolute, or its partner
    is missing). The message names the setting and never its value."""


def _env(environ):
    return os.environ if environ is None else environ


def _clean(value):
    """An absolute setting value with trailing slashes removed."""
    stripped = value.rstrip('/')
    return stripped or '/'


def split(environ=None):
    """Whether the control root is its own directory (the setting is live
    and set). False means today's layout."""
    return bool(LIVE and _env(environ).get(CONTROL_SETTING))


def _absolute_setting(name, environ):
    value = _env(environ).get(name) or ''
    if not value:
        raise ControlStateError(
            f'{name} is not set; it is required when {CONTROL_SETTING} is set')
    if not value.startswith('/'):
        raise ControlStateError(f'{name} is not an absolute path')
    return Path(_clean(value))


def control_root(state_dir, environ=None):
    """The directory for files only fleetd and its own scripts write.

    Today's state directory, as given, unless the layout is split; then
    `FLEET_CONTROL_STATE_DIR`, which must be absolute. The path is not
    resolved: a root that is a symbolic link is returned as it was set.
    """
    if not split(environ):
        return Path(state_dir)
    return _absolute_setting(CONTROL_SETTING, environ)


def exchange_root(state_dir, environ=None):
    """The parent of the per-ticket exchange directories.

    Today's state directory unless the layout is split; then
    `FLEET_WORKER_EXCHANGE_DIR`, which must be set and absolute.
    """
    if not split(environ):
        return Path(state_dir)
    # Refuse a bad control setting first, so the message names the cause.
    _absolute_setting(CONTROL_SETTING, environ)
    return _absolute_setting(EXCHANGE_SETTING, environ)


def exchange_dir(state_dir, tid, environ=None):
    """The directory a ticket's worker and fleetd hand files through.

    Today's state directory unless the layout is split; then
    `<exchange root>/<tid>`. Creates nothing.
    """
    if not split(environ):
        return Path(state_dir)
    return exchange_root(state_dir, environ) / tid


def log_dir(state_dir, environ=None):
    """The directory of the per-ticket logs.

    Today's rule unless the layout is split: an absolute
    `FLEET_PIPELINE_LOG_DIR`, then the `$REPOS_ROOT/.ticket-auto/log-dir`
    anchor, then `FLEET_PIPELINE_LOG_DIR` as set, then the state directory;
    and the state directory as given when that is where it lands. This is
    `supervisor._pipeline_log_dir`'s answer (a test holds the two equal).

    Split: an absolute `FLEET_PIPELINE_LOG_DIR` only. The anchor is a file
    in a directory a worker owns, so control does not read it.
    """
    env = _env(environ)
    if split(environ):
        return _absolute_setting(LOG_SETTING, environ)
    try:
        today = env.get(LOG_SETTING) or str(state_dir)
        resolved = str(Path(
            _log_dir_mod.resolve_log_dir(fallback=today, env=env)).resolve())
        if resolved == str(Path(state_dir).resolve()):
            return Path(state_dir)
    except (OSError, RuntimeError):
        return Path(state_dir)
    return Path(resolved)


# kind -> (root, name today, name when split). A name is a format string
# over the caller's parts. `root` says which directory holds the kind when
# the layout is split; today every kind but the last two is in the state
# directory, the cursor is beside the outbox in the log dir, and the pidfile
# is in the scratch directory.
_KINDS = {
    'hook-record': ('exchange', '{tid}-gen{generation}-hook.json',
                    'gen{generation}-hook.json'),
    'stop-file': ('exchange', 'ticket-auto-{tid}-{stop_type}-stop',
                  '{stop_type}-stop'),
    'bg-ledger': ('exchange', 'ticket-auto-{tid}-bgpids.txt', 'bgpids.txt'),
    'hook-accepted': ('control', '{tid}-gen{generation}-hook.accepted.json',
                      '{tid}-gen{generation}-hook.accepted.json'),
    'notify-state': ('control', '{tid}-{name}.json', '{tid}-{name}.json'),
    'board-cursor': ('control', '.{tid}-cursor-{board}.{ext}',
                     '.{tid}-cursor-{board}.{ext}'),
    'pidfile': ('control', 'fleetd.pid', 'fleetd.pid'),
}

# Where each of these kinds is today, when it is not the state directory.
_TODAY_PLACE = {'board-cursor': 'log_dir', 'pidfile': 'scratch'}


def kinds():
    """The kinds `path` builds, sorted."""
    return sorted(_KINDS)


def path(kind, state_dir=None, environ=None, **parts):
    """The path of one file of a kind this module owns.

    Parts by kind:
      hook-record    tid, generation
      stop-file      tid, stop_type (`pinger` or `watchdog`)
      bg-ledger      tid
      hook-accepted  tid, generation
      notify-state   tid, name (`hold-notify`, `slack-thread`, …)
      board-cursor   tid, board, ext (`json` or `lock`), log_dir
      pidfile        scratch (the private per-user scratch directory)

    Today's layout: the state directory as given (`log_dir` for the cursor,
    `scratch` for the pidfile) and today's name. Split layout: the kind's
    root, and for an exchange kind `<exchange root>/<tid>/` with the short
    name. Raises KeyError for a kind this module does not own and for a
    missing part; ControlStateError for an unusable setting.
    """
    root, today_name, split_name = _KINDS[kind]
    if not split(environ):
        place = _TODAY_PLACE.get(kind)
        base = Path(parts[place]) if place else Path(state_dir)
        return base / today_name.format(**parts)
    if root == 'exchange':
        return exchange_dir(state_dir, parts['tid'], environ) / (
            split_name.format(**parts))
    return control_root(state_dir, environ) / split_name.format(**parts)
