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

and, for `FLEET_CONTROL_FACTS` (control-recorded-facts; nothing writes
them with the flag off):

    ledger              the decision ledger directory, `control-ledger`
                        (its head file, `control-ledger.head.json`, is
                        beside it)
    ledger-blobs        the ledger's stored copies, `control-ledger/blobs`
    ledger-pending      fleetd's pending ledger intents
    facts               the directory of the per-ticket facts files
    control-hold        the tickets paused by a contradiction
    merge-observations  the control copy of merge-poll's observations
    facts-status        fleetd's control-facts health, for the dashboard
    facts-switch        `control-facts.on`: a running flag-on fleetd's pid
                        and start time, read by a person's approve.sh

and, only with a deployment file (two-user-split P1, `fleetd/assurance.py`):

    self-check          the self-check's result and its notice marks, for
                        the dashboard and the monitor

These are in the control root in both layouts. The migration of an
existing deployment (a later phase) moves the whole state directory, the
ledger with it; `_IN_USE_PATTERNS` does not list them on purpose.

Every other kind keeps its current code and is counted by
`tests/test_state_files_static.py`.

Three roots:

    control root   files only fleetd and its own scripts write
    exchange root  one directory per ticket for the few files a worker and
                   fleetd hand to each other
    log dir        the per-ticket logs, which a worker writes

**Nothing moves unless `FLEET_CONTROL_STATE_DIR` is set.** Unset, every
function returns today's directory: the control root and the exchange
directory are the state directory, the log dir follows today's rule, and
every path is the one built before this module existed.

Set (the split layout), together with `FLEET_WORKER_EXCHANGE_DIR` and an
absolute `FLEET_PIPELINE_LOG_DIR`: the control root is fleetd's state
directory, a ticket's exchange files are under `<exchange root>/<tid>/`,
and the log dir comes from the setting alone (the workspace anchor is not
read). `refusals()` lists why a set configuration cannot be used; fleetd
does not start while it lists anything, and `fleet-env-check.sh` shows each
as an error row.

The board cursor and its lock are in the control root in the split layout;
the pipeline's cursor library (`board-cursor.sh`) follows the same setting,
and reads a cursor left beside the outbox as the start point of a board
that has none in the control root yet. The pidfile is `<control root>/
fleetd.pid` in the split layout; fleetd probes the scratch pidfile, where
it was, before it takes the new one.

**This is a layout, not a protection.** fleetd and its workers are one
Linux user, so a worker can write every one of these directories whatever
they are called.

Stdlib only; runs as a script too (`control_state.py refusals`, for the env
check). Bash twin: `_fleet_control_dir` and `_fleet_exchange_dir` in
`lib/fleet-config.sh`; `tests/fixtures/state-files/root-cases.tsv` holds
both to the same rows.
"""

import fnmatch
import json
import os
import re
import stat
import sys
from collections import namedtuple
from pathlib import Path

try:
    from fleetd import log_dir as _log_dir_mod
except ImportError:  # run as a plain script
    _own = os.path.dirname(os.path.realpath(__file__))
    if _own not in sys.path:  # `PYTHONSAFEPATH` leaves a script's folder out
        sys.path.insert(0, _own)
    import log_dir as _log_dir_mod

CONTROL_SETTING = 'FLEET_CONTROL_STATE_DIR'
EXCHANGE_SETTING = 'FLEET_WORKER_EXCHANGE_DIR'
LOG_SETTING = 'FLEET_PIPELINE_LOG_DIR'

# Whether the two settings are read at all. True since the start-up
# refusals exist (`refusals`); a test sets it False to compare with the
# layout before.
LIVE = True

STORE_NAME = 'fleet-state.db'
PUSHER_SETTING = 'FLEET_BOARD_PUSHER_ENABLE'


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


def resolved_log_dir(state_dir, environ=None):
    """The per-ticket log dir as an absolute path (a str), resolved against
    the current directory. This is the value fleetd hands to bash.

    Today's rule unless the layout is split: an absolute
    `FLEET_PIPELINE_LOG_DIR`, then the `$REPOS_ROOT/.ticket-auto/log-dir`
    anchor, then `FLEET_PIPELINE_LOG_DIR` as set, then the state directory.

    Split: an absolute `FLEET_PIPELINE_LOG_DIR` only. The anchor is a file
    in a directory a worker owns, so control does not read it. Raises
    ControlStateError when the setting is not absolute (fleetd refuses to
    start in that case, so a running fleetd does not get here).
    """
    env = _env(environ)
    if split(environ):
        setting = _absolute_setting(LOG_SETTING, environ)
        if _worker_zones_active():
            # Two-user deployment: the folder is a worker's, so no link in
            # its path decides where control reads. The hardened reader
            # walks this name and refuses one.
            return os.path.abspath(setting)
        return str(setting.resolve())
    today = env.get(LOG_SETTING) or str(state_dir)
    return str(Path(
        _log_dir_mod.resolve_log_dir(fallback=today, env=env)).resolve())


def _worker_file():
    """The hardened reader and writer, imported on first use."""
    try:
        from fleetd import worker_file
    except ImportError:
        import worker_file
    return worker_file


def _worker_zones_active():
    """Whether this process runs under the rules of a two-user deployment
    (`open_worker_zones`). Never true without a deployment file."""
    return _worker_file().zones_active()


def worker_zone_roots(state_dir, environ=None, cwd=None):
    """The folders a worker can write, as paths: the pipeline log
    directory, the exchange root, `REPOS_ROOT`, the tickets root (fleetd's
    current directory) and the scratch directory. Only absolute settings
    are taken; what is not set is left out."""
    env = _env(environ)
    cwd = cwd or os.getcwd()
    state_dir = state_dir or cwd
    roots = []
    for get in (lambda: resolved_log_dir(state_dir, environ),
                lambda: exchange_root(state_dir, environ)):
        try:
            roots.append(str(get()))
        except (ControlStateError, OSError, RuntimeError):
            pass
    for value in (env.get('REPOS_ROOT') or '', cwd,
                  env.get('TICKET_TMP_DIR') or ''):
        if value.startswith('/'):
            roots.append(value)
    return list(dict.fromkeys(roots))


def open_worker_zones(deployment, state_dir, environ=None, cwd=None,
                      **options):
    """Two-user deployment: from now on this process reaches every file
    outside the control directory by descriptor, with no link followed
    (`worker_file.zones_open`). With no deployment file, or one that says
    one user, the rules of before. Returns whether the rules are on.

    A deployment file that cannot be trusted counts as two-user and names
    no worker, so nothing is appended to a worker's file. Without the
    control directory setting there is no folder a worker cannot write
    (the self-check then fails on `control-dir`), so every path is walked.
    """
    worker_file = _worker_file()
    worker_file.zones_close()
    if not deployment.two_user:
        return False
    worker = (deployment.data or {}).get('worker_uid')
    options.setdefault('workspace_gid',
                       (deployment.data or {}).get('workspace_gid'))
    control = (str(control_root(state_dir, environ)) if split(environ)
               else None)
    # First with no folder named, so that the settings are read below as
    # they are written (`resolved_log_dir`), never through a link.
    worker_file.zones_open([], control, worker, **options)
    if split(environ):
        try:
            options.setdefault('exchange_root',
                               str(exchange_root(state_dir, environ)))
        except (ControlStateError, OSError, RuntimeError):
            pass
    worker_file.zones_open(worker_zone_roots(state_dir, environ, cwd),
                           control, worker, **options)
    return True


def log_dir(state_dir, environ=None, resolved=None):
    """The directory of the per-ticket logs: the one rule, for fleetd's own
    reads and writes (`supervisor._pipeline_log_dir` is this function).

    `resolved_log_dir`'s answer; and the state directory as given when that
    is where it lands, so in the normal deployment every path built from it
    is the one built before. `resolved` replaces `resolved_log_dir` (the
    supervisor passes its own wrapper, which tests patch).

    A path that cannot be resolved (a link loop, an unreadable parent)
    reads as the state directory, because the callers, the reap path among
    them, are fail-soft. Raises ControlStateError only for a split layout
    whose log setting is not absolute; the supervisor's wrapper never does.
    """
    try:
        if resolved is not None:
            answer = resolved(state_dir)
        else:
            answer = resolved_log_dir(state_dir, environ)
        if answer == str(Path(state_dir).resolve()):
            return Path(state_dir)
    except (OSError, RuntimeError):
        return Path(state_dir)
    return Path(answer)


#: How the name of the kind `hook-accepted` ends, in both layouts.
ACCEPTED_COPY_END = '-hook.accepted.json'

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
    'hook-accepted': ('control', '{tid}-gen{generation}' + ACCEPTED_COPY_END,
                      '{tid}-gen{generation}' + ACCEPTED_COPY_END),
    'notify-state': ('control', '{tid}-{name}.json', '{tid}-{name}.json'),
    'board-cursor': ('control', '.{tid}-cursor-{board}.{ext}',
                     '.{tid}-cursor-{board}.{ext}'),
    'pidfile': ('control', 'fleetd.pid', 'fleetd.pid'),
    # control-recorded-facts (FLEET_CONTROL_FACTS). One name in both
    # layouts: the control root is the state directory when unsplit.
    'ledger': ('control', 'control-ledger', 'control-ledger'),
    'ledger-blobs': ('control', 'control-ledger/blobs',
                     'control-ledger/blobs'),
    'ledger-pending': ('control', 'ledger-pending.jsonl',
                       'ledger-pending.jsonl'),
    'facts': ('control', 'ticket-facts', 'ticket-facts'),
    'control-hold': ('control', 'control-holds.json', 'control-holds.json'),
    'merge-observations': ('control', 'merge-observations.jsonl',
                           'merge-observations.jsonl'),
    'facts-status': ('control', 'control-facts-status.json',
                     'control-facts-status.json'),
    'facts-switch': ('control', 'control-facts.on', 'control-facts.on'),
    # dispatch-faults-everywhere B1: this fleetd holds waiting entries.
    'queue-waits-switch': ('control', 'fleetd-queue-waits.on',
                           'fleetd-queue-waits.on'),
    # two-user-split P1: the self-check status and its notice marks, written
    # only when a deployment file is present.
    'self-check': ('control', 'fleetd-self-check.json',
                   'fleetd-self-check.json'),
    # two-user-split P2: tickets whose worker the spawner does not start.
    'spawn-hold': ('control', 'fleetd-spawn-hold.json',
                   'fleetd-spawn-hold.json'),
    # The failed tracker reads of each gate hold (gate_hold.note_fetch_probe).
    'gate-fetch-probes': ('control', 'fleetd-gate-fetch-probes.json',
                          'fleetd-gate-fetch-probes.json'),
    # dispatch-faults-everywhere R1: the start records of a fleetd that is
    # not managed (start_book.py). Only fleetd reads it.
    'start-book': ('control', 'fleetd-starts.json', 'fleetd-starts.json'),
    # plugin-repo-split: how many tickets are worked at once, changed while
    # fleetd runs, and the last good number (ticket_cap.py).
    'ticket-cap': ('control', 'fleetd-ticket-cap', 'fleetd-ticket-cap'),
    'ticket-cap-last': ('control', 'fleetd-ticket-cap.last',
                        'fleetd-ticket-cap.last'),
    # plugin-repo-split D14: the pipeline comes from another marketplace
    # than fleet-controller (marketplace_mix.py).
    'marketplace-mix': ('control', 'fleetd-marketplace.json',
                        'fleetd-marketplace.json'),
}

# Where each of these kinds is today, when it is not the state directory.
_TODAY_PLACE = {'board-cursor': 'log_dir', 'pidfile': 'scratch'}

# Every kind follows the split layout. The board cursor moved together with
# the pipeline's `board-cursor.sh`, which writes it (moving one side alone
# would give two cursors). The pidfile is `<control root>/fleetd.pid`, and
# `supervisor.InstanceLock` probes the scratch pidfile (the old place)
# before it takes the new one, so two fleetds can never each hold one.

# What a state directory in use holds besides the store: the spawn queue,
# a fence and a run record (their catalogue patterns). `NOT_MIGRATED` reads
# them, so a deployment that runs with the store off is seen too.
_IN_USE_PATTERNS = ('fleet-*-spawn-queue.jsonl', '*-fence', '*-run.json',
                    '*-last-generation', '*-post-dispatch.json',
                    'kill-requests')

#: The kernel setting that stops a user from hard-linking a file they do
#: not own or cannot write. It is the protection against a planted hard
#: link; the link count fleetd reads is only a warning.
PROTECTED_HARDLINKS = '/proc/sys/fs/protected_hardlinks'

#: The notifier's two settings (`lib/fleet-notify.sh`). With the control
#: setting set, a token without a channel is a start-up refusal.
NOTIFY_TOKEN_SETTING = 'SLACK_BOT_TOKEN'
NOTIFY_CHANNEL_SETTING = 'SLACK_CHANNEL'

_REPOS_ROOT_RE = re.compile(r'^`?REPOS_ROOT`?\s*[=:]\s*`?([^`\s]+)')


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
      board-cursor   tid, board, ext (`json` or `lock`), log_dir (today's
                     layout only)
      pidfile        scratch (the private per-user scratch directory;
                     needed in today's layout only)
      ledger, ledger-blobs, ledger-pending, facts, control-hold,
      merge-observations, facts-status, facts-switch, self-check,
      spawn-hold, gate-fetch-probes, start-book, queue-waits-switch,
      ticket-cap, ticket-cap-last, marketplace-mix
                     none

    Today's layout: the state directory as given (`log_dir` for the cursor,
    `scratch` for the pidfile) and today's name. Split layout: the kind's
    root, and for an exchange kind `<exchange root>/<tid>/` with the short
    name.
    Raises KeyError for a kind this module does not own
    and for a missing part; ControlStateError for an unusable setting.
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


# ── Start-up refusals ───────────────────────────────────────────────────────

#: One reason a set configuration cannot be used. `setting` is the name of
#: the setting at fault; `message` never holds a setting's value.
Refusal = namedtuple('Refusal', 'code setting message')


def _inside(inner, outer):
    """Whether directory `inner` is `outer` or below it (both resolved)."""
    try:
        a, b = Path(inner).resolve(), Path(outer).resolve()
    except (OSError, RuntimeError):
        return False
    return a == b or b in a.parents


def _version_ge(have, minimum):
    """Whether version `have` is at least `minimum`: the first four dotted
    numbers, as `lib/plugin-root.sh` compares them."""
    def parts(text):
        out = []
        for piece in (str(text).split('.') + ['0'] * 4)[:4]:
            digits = ''
            for char in piece:
                if not char.isdigit():
                    break
                digits += char
            out.append(int(digits or 0))
        return out
    return parts(have) >= parts(minimum)


def _requires_states(fleet_root):
    """[(needed plugin, state)] for this plugin's `requires.tsv`: `ok`,
    `below` (older than the minimum), `missing` (the plugin resolves to no
    folder) or `unknown` (its version cannot be read). The rule of
    `plugin_requires_report` in `lib/plugin-root.sh`, without a process.
    [] when the file cannot be read."""
    try:
        from fleetd import plugin_root as _plugin_root
    except ImportError:
        import plugin_root as _plugin_root
    try:
        lines = (Path(fleet_root) / 'requires.tsv').read_text().splitlines()
    except OSError:
        return []
    states = []
    for line in lines:
        fields = line.rstrip('\r').split('\t')
        # A data line starts with a plugin name; a comment line does not.
        if len(fields) < 2 or not fields[0][:1].isalpha():
            continue
        needs, minimum = fields[0], fields[1].strip()
        try:
            root = _plugin_root.plugin_root(needs)
        except Exception:  # noqa: BLE001 - an unreadable record is "missing"
            root = None
        if not root:
            states.append((needs, 'missing'))
            continue
        try:
            have = json.loads((Path(root) / '.claude-plugin'
                               / 'plugin.json').read_text()).get('version')
        except (OSError, ValueError, AttributeError):
            have = None
        if not isinstance(have, str) or not have:
            states.append((needs, 'unknown'))
        else:
            states.append(
                (needs, 'ok' if _version_ge(have, minimum) else 'below'))
    return states


def _in_use(directory):
    """Whether `directory` holds a file of a deployment in use: a spawn
    queue, a fence, a run record, a last-generation record, a post-dispatch
    record or the kill-requests directory. Raises OSError when it cannot be
    listed."""
    names = os.listdir(directory)
    return any(fnmatch.fnmatchcase(name, pattern)
               for name in names for pattern in _IN_USE_PATTERNS)


def _has(directory, name):
    """Whether `directory/name` exists; OSError when that cannot be told
    (Path.exists hides a permission error as False)."""
    try:
        os.lstat(os.path.join(directory, name))
    except FileNotFoundError:
        return False
    except NotADirectoryError:
        return False
    return True


def _not_migrated(old, control):
    """Whether `old` holds a deployment's files that `control` lacks."""
    if not os.path.isdir(old):
        if os.path.lexists(old):
            raise OSError('not a directory')
        return False
    control_there = os.path.isdir(control)
    if _has(old, STORE_NAME) and not (control_there
                                      and _has(control, STORE_NAME)):
        return True
    return _in_use(old) and not (control_there and _in_use(control))


def repos_root(environ=None, project_dir=None):
    """`REPOS_ROOT` the way `fleet-env-check.sh` resolves it: the
    environment, else the first `REPOS_ROOT = value` line of `CLAUDE.md` in
    the project directory (fleetd's working directory). None when neither
    names an absolute path.

    With `FLEET_CONTROL_STATE_DIR` set the environment is the only source:
    `CLAUDE.md` is a file in the workspace, which a worker can write, and a
    control setting is never taken from it (control-trust-audit). The
    start-up refusal `REPOS_ROOT_NOT_IN_ENV` says so to the operator."""
    env = _env(environ)
    value = env.get('REPOS_ROOT') or ''
    if not value and not (LIVE and env.get(CONTROL_SETTING)):
        try:
            base = Path(project_dir) if project_dir else Path.cwd()
            with open(base / 'CLAUDE.md', encoding='utf-8',
                      errors='replace') as handle:
                for line in handle:
                    match = _REPOS_ROOT_RE.match(line)
                    if match:
                        value = match.group(1)
                        break
        except OSError:
            value = ''
    return Path(value) if value.startswith('/') else None


def scratch_dir(environ=None):
    """The workers' scratch directory: `$TICKET_TMP_DIR`, else
    `/tmp/ticket-auto-<euid>` (the rule of `ticket-tmp.sh`)."""
    value = _env(environ).get('TICKET_TMP_DIR') or ''
    return Path(value) if value else Path(f'/tmp/ticket-auto-{os.geteuid()}')


def _protected_hardlinks():
    """The kernel setting's text, or None when it cannot be read."""
    try:
        with open(PROTECTED_HARDLINKS, encoding='ascii') as handle:
            return handle.read().strip()
    except (OSError, ValueError):
        return None


def _unsafe_parent(directory):
    """The nearest existing ancestor of `directory` when another user can
    write it and it is not sticky (they could then replace the directory),
    else None. A parent that cannot be read counts."""
    current = Path(directory).parent
    for _ in range(64):
        try:
            st = os.stat(current)
        except FileNotFoundError:
            if current.parent == current:
                return None
            current = current.parent
            continue
        except OSError:
            return current
        if (st.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
                and not st.st_mode & stat.S_ISVTX):
            return current
        return None
    return current


def check_control_root(control):
    """The reason an existing control root cannot be used (a `worker_file`
    reason code: a link, another owner, group or other may write it), or
    None. An absent directory is None: the gate makes it 0700."""
    try:
        from fleetd import worker_file as _worker_file
    except ImportError:
        import worker_file as _worker_file
    opened = _worker_file.open_root(control, private=True)
    if opened.ok:
        os.close(opened.data)
        return None
    return None if opened.reason == _worker_file.ABSENT else opened.reason


def refusals(old_state_dir, environ=None, requires=None, project_dir=None,
             modules_missing=None):
    """Why this configuration must not run, as a list of `Refusal`; empty
    when `FLEET_CONTROL_STATE_DIR` is unset or everything is usable.

    `old_state_dir` is the state directory fleetd would use without the
    setting (`FLEET_STATE_DIR`, else the workspace). `requires` replaces the
    requires check (a callable that returns [(plugin, state)]); tests pass
    one.

      CONTROL_DIR_NOT_ABSOLUTE   the control setting is a relative path
      LOG_DIR_NOT_ABSOLUTE       `FLEET_PIPELINE_LOG_DIR` unset or relative
      EXCHANGE_DIR_NOT_ABSOLUTE  `FLEET_WORKER_EXCHANGE_DIR` unset or relative
      ROOTS_NESTED               the control root is inside `REPOS_ROOT`
                                 (the environment, else `CLAUDE.md`), the
                                 log dir or the exchange root, or one of
                                 those is inside the control root; or the
                                 control root is inside the workers'
                                 scratch directory, the fleetd workspace or
                                 the state directory used before
      CONTROL_DIR_UNSAFE         the control root exists and is a link, is
                                 another user's, or group or other may
                                 write it; or its parent can be written by
                                 another user and is not sticky
      HARDLINKS_UNPROTECTED      the kernel setting `fs.protected_hardlinks`
                                 is not 1, or cannot be read
      NOT_MIGRATED               the old state directory holds a store and
                                 the control root holds none; or it holds a
                                 file of a deployment in use
                                 (`_IN_USE_PATTERNS`) and the control root
                                 holds none. When the old state directory is
                                 the control root itself, the workspace is
                                 examined in its place. A directory that
                                 cannot be read is refused too
      PIPELINE_TOO_OLD           ticket-auto-pipeline is below this plugin's
                                 `requires.tsv` minimum, or not installed
      PUSHER_OFF                 the board pusher is disabled
      PROJECTION_UNAVAILABLE     fleetd cannot load its pusher or its hold
                                 module, so nothing would project
      REPOS_ROOT_NOT_IN_ENV      `REPOS_ROOT` is not an absolute path in
                                 fleetd's own environment (the workspace
                                 `CLAUDE.md` is not read for it here)
      NOTIFY_CHANNEL_NOT_IN_ENV  a notifier token (`SLACK_BOT_TOKEN`) is set
                                 and `SLACK_CHANNEL` is not in fleetd's own
                                 environment
    """
    env = _env(environ)
    if not (LIVE and env.get(CONTROL_SETTING)):
        return []
    found = []
    roots = {}
    for code, name in (('CONTROL_DIR_NOT_ABSOLUTE', CONTROL_SETTING),
                       ('LOG_DIR_NOT_ABSOLUTE', LOG_SETTING),
                       ('EXCHANGE_DIR_NOT_ABSOLUTE', EXCHANGE_SETTING)):
        try:
            roots[name] = _absolute_setting(name, env)
        except ControlStateError as exc:
            found.append(Refusal(code, name, str(exc)))
    control = roots.get(CONTROL_SETTING)
    if control is not None:
        others = [(LOG_SETTING, roots.get(LOG_SETTING)),
                  (EXCHANGE_SETTING, roots.get(EXCHANGE_SETTING)),
                  ('REPOS_ROOT', repos_root(env, project_dir))]
        for name, other in others:
            if other is None:
                continue
            if _inside(control, other):
                found.append(Refusal(
                    'ROOTS_NESTED', CONTROL_SETTING,
                    f'{CONTROL_SETTING} is inside the directory {name} '
                    f'names; the control directory must be outside every '
                    f'directory a worker writes'))
            elif _inside(other, control):
                found.append(Refusal(
                    'ROOTS_NESTED', name,
                    f'the directory {name} names is inside '
                    f'{CONTROL_SETTING}; a directory a worker writes must '
                    f'be outside the control directory'))
        old = Path(old_state_dir) if old_state_dir else None
        workspace = Path(env.get('FLEETD_WORKSPACE') or '.')
        same = (old is not None and _inside(old, control)
                and _inside(control, old))
        for what, place in (
                ('the workers\' scratch directory', scratch_dir(env)),
                ('the fleetd workspace', workspace),
                ('the state directory used before', old)):
            if place is None or (place == old and same):
                continue
            if _inside(control, place):
                found.append(Refusal(
                    'ROOTS_NESTED', CONTROL_SETTING,
                    f'{CONTROL_SETTING} is inside {what}; the control '
                    f'directory must be outside every directory a worker '
                    f'writes'))
        reason = check_control_root(control)
        if reason is not None:
            found.append(Refusal(
                'CONTROL_DIR_UNSAFE', CONTROL_SETTING,
                f'the directory {CONTROL_SETTING} names cannot be used '
                f'({reason}): it must be a real directory of fleetd\'s own '
                f'user that no group and no other user can write'))
        elif _unsafe_parent(control) is not None:
            found.append(Refusal(
                'CONTROL_DIR_UNSAFE', CONTROL_SETTING,
                f'the parent of the directory {CONTROL_SETTING} names can '
                f'be written by another user and is not sticky, so the '
                f'control directory could be replaced'))
        # The directory used before; when that is the control root itself
        # (FLEET_STATE_DIR already names it), the workspace, which is where
        # a deployment with no FLEET_STATE_DIR kept its state.
        examined = workspace if (old is None or same) else old
        try:
            if _inside(examined, control) and _inside(control, examined):
                migrated = True
            else:
                migrated = not _not_migrated(str(examined), str(control))
        except OSError:
            migrated = False
        if not migrated:
            found.append(Refusal(
                'NOT_MIGRATED', CONTROL_SETTING,
                f'the deployment is not migrated: the state directory used '
                f'before (or the workspace) holds a store, a spawn queue, a '
                f'fence, a run record or another file of a deployment in '
                f'use, or cannot be read, and the directory '
                f'{CONTROL_SETTING} names holds none. Unset '
                f'{CONTROL_SETTING} to run as before; the '
                f'migration of an existing deployment comes with a later '
                f'release'))
    if not (env.get('REPOS_ROOT') or '').startswith('/'):
        found.append(Refusal(
            'REPOS_ROOT_NOT_IN_ENV', 'REPOS_ROOT',
            f'REPOS_ROOT is not set to an absolute path in fleetd\'s own '
            f'environment; with {CONTROL_SETTING} set it is never read '
            f'from the workspace CLAUDE.md, which a worker can write. Set '
            f'REPOS_ROOT where fleetd is started'))
    if env.get(NOTIFY_TOKEN_SETTING) and not env.get(NOTIFY_CHANNEL_SETTING):
        found.append(Refusal(
            'NOTIFY_CHANNEL_NOT_IN_ENV', NOTIFY_CHANNEL_SETTING,
            f'{NOTIFY_TOKEN_SETTING} is set and {NOTIFY_CHANNEL_SETTING} '
            f'is not in fleetd\'s own environment; with {CONTROL_SETTING} '
            f'set the notice channel is never read from the workspace '
            f'CLAUDE.md. Set {NOTIFY_CHANNEL_SETTING} where fleetd is '
            f'started, or unset the token'))
    if _protected_hardlinks() != '1':
        found.append(Refusal(
            'HARDLINKS_UNPROTECTED', CONTROL_SETTING,
            f'the kernel setting fs.protected_hardlinks is not 1 (or cannot '
            f'be read); {CONTROL_SETTING} needs it, because it is what '
            f'stops a worker from hard-linking a file it does not own into '
            f'a directory fleetd writes'))
    if requires is None:
        fleet_root = Path(__file__).resolve().parent.parent
        states = _requires_states(fleet_root)
    else:
        states = requires()
    for plugin, state in states:
        if state in ('below', 'missing'):
            what = ('not installed' if state == 'missing'
                    else 'older than the minimum in requires.tsv')
            found.append(Refusal(
                'PIPELINE_TOO_OLD', CONTROL_SETTING,
                f'{plugin} is {what}; {CONTROL_SETTING} needs the version '
                f'that keeps the worker exchange files in their own '
                f'directory and the board cursors in the control '
                f'directory, and whose outbox drain does nothing inside a '
                f'worker'))
    if env.get(PUSHER_SETTING, 'true') == 'false':
        found.append(Refusal(
            'PUSHER_OFF', PUSHER_SETTING,
            f'{PUSHER_SETTING}=false cannot be used with '
            f'{CONTROL_SETTING}: the pusher is what projects a worker\'s '
            f'events to the board'))
    missing = (projection_modules_missing() if modules_missing is None
               else list(modules_missing))
    if missing:
        found.append(Refusal(
            'PROJECTION_UNAVAILABLE', CONTROL_SETTING,
            f'fleetd cannot load {", ".join(missing)}; with '
            f'{CONTROL_SETTING} set nothing else projects a worker\'s '
            f'events to the board'))
    return found


PROJECTION_MODULES = ('pusher', 'gate_hold')


def projection_modules_missing():
    """The names in `PROJECTION_MODULES` that cannot be imported. In the
    split layout a worker does not drain its own outbox, so a fleetd that
    cannot load them projects nothing."""
    import importlib
    # Run as a plain script (the env check), the package is not on the
    # path: its parent directory is added, as fleetd's own start has it.
    parent = str(Path(__file__).resolve().parent.parent)
    if parent not in sys.path:
        sys.path.append(parent)
    missing = []
    for name in PROJECTION_MODULES:
        try:
            importlib.import_module(f'fleetd.{name}')
        except Exception:  # noqa: BLE001 - any failure to load is "missing"
            missing.append(name)
    return missing


# ── Projection marker ─────────────────────────────────────────────────────

PROJECTION_MARKER = 'projection-by-fleetd'
PROJECTION_MARKER_TEXT = (
    'fleetd projects this deployment\'s ticket events to the board. An '
    'outbox drain run without FLEET_CONTROL_STATE_DIR does nothing while '
    'this file exists.\n')


def projection_marker_path(environ=None, project_dir=None):
    """`$REPOS_ROOT/.ticket-auto/projection-by-fleetd`, or None with no
    `REPOS_ROOT`. The file says one thing: fleetd does the projection. It
    carries no path and nothing reads its content."""
    root = repos_root(environ, project_dir)
    return None if root is None else root / '.ticket-auto' / PROJECTION_MARKER


def sync_projection_marker(environ=None, project_dir=None):
    """Write the marker in the split layout, remove it otherwise. Called by
    fleetd at start. Returns `written`, `removed`, `absent` (nothing to
    remove), `no-root` or `failed`; never raises.

    The marker is beside the log-dir anchor, in a directory a worker can
    write, so it is written through the hardened writer and never through
    a link. A forged marker only stops a person's immediate drain (the
    pusher still projects); a removed one gives back the drain as it was.
    """
    try:
        try:
            from fleetd import worker_file
        except ImportError:
            import worker_file
        path = projection_marker_path(environ, project_dir)
        if path is None:
            return 'no-root'
        if split(environ):
            # Two-user deployment: the folder is in a worker's directory, so
            # control does not make it; without it the write below fails.
            if not worker_file.zones_active():
                try:
                    os.makedirs(path.parent, exist_ok=True)
                except OSError:
                    return 'failed'
            made = worker_file.write_atomic_path(
                str(path), PROJECTION_MARKER_TEXT)
            return 'written' if made.ok else 'failed'
        if not os.path.lexists(path):
            return 'absent'
        gone = worker_file.remove_path(str(path))
        return 'removed' if gone.ok else 'failed'
    except Exception:  # noqa: BLE001 - never a reason to stop the start
        return 'failed'


def main(argv=None):
    """`control_state.py refusals [--state-dir DIR] [--project-dir DIR]`:
    one line per refusal,
    `<code><TAB><setting><TAB><message>`; exit 0 with none, 1 with any."""
    args = list(sys.argv[1:] if argv is None else argv)
    if not args or args[0] != 'refusals':
        print('usage: control_state.py refusals [--state-dir DIR]',
              file=sys.stderr)
        return 2
    old = ''
    if '--state-dir' in args:
        index = args.index('--state-dir')
        old = args[index + 1] if index + 1 < len(args) else ''
    if not old:
        old = os.environ.get('FLEET_STATE_DIR') or os.environ.get(
            'FLEETD_WORKSPACE') or '.'
    project = None
    if '--project-dir' in args:
        index = args.index('--project-dir')
        project = args[index + 1] if index + 1 < len(args) else None
    found = refusals(old, project_dir=project or None)
    for refusal in found:
        print(f'{refusal.code}\t{refusal.setting}\t{refusal.message}')
    return 1 if found else 0


if __name__ == '__main__':
    sys.exit(main())
