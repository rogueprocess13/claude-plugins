"""Two checks of the folder `FLEET_SCRIPT_ROOT` names, made once at start.

    script_root_missing(root)
        The files control looks up by name that the root does not hold.
        fleetd refuses to start on a non-empty answer (`incomplete_refusal`,
        code `SCRIPT_ROOT_INCOMPLETE`): without the check each lookup would
        fail by itself later, one ticket at a time, and the detection scan
        hides the stderr line of a library it cannot load.
    script_root_trust_problem(root)
        Why a worker could change the root, as a short text, or None. With
        one Linux user it is a warning: fleetd prints one line at start and
        goes on. There is no setting for it. In a two-user deployment
        (`helper.two_user`, from the deployment file only) it is a refusal
        (`trust_refusal`, code `SCRIPT_ROOT_NOT_TRUSTED`; two-user-split
        P7): fleetd does not start, and the self-check's item `script-root`
        fails when the folder changes later. The workers' home is then the
        home of the worker's user, not fleetd's own `HOME`.

The list of files is `script_root_files.txt` beside this module, plus three
kinds read from the root itself: every `script` and every
ticket-auto-pipeline `agent` its dispatch table names, and every board driver
in `FLEET_BOARD_DRIVERS`. `tests/test_script_root_files.py` holds the list to
the lookup sites. Three more things count as "missing": a dispatch table
that is not valid JSON, a board driver name that is not a plain name, and a
root older than this fleet-controller needs. The build script writes the
pipeline version it copied to `pipeline-version` in the root; a root with no
such file, or with a version below the `ticket-auto-pipeline` line of
`requires.tsv`, is refused, because it passes every file check and still
lacks the code that reads the root.

Neither check is a protection while fleetd and its workers are one Linux
user: a worker can write the root however it is laid out, and nothing here
compares a file's content with anything. With the setting unset nothing in
this module runs.

Stdlib only. Nothing here raises.
"""

import json
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

try:
    from fleetd import helper as _helper
except ImportError:  # run beside helper.py as a script (the env check)
    _own = os.path.dirname(os.path.realpath(__file__))
    if _own not in sys.path:  # `PYTHONSAFEPATH` leaves a script's folder out
        sys.path.insert(0, _own)
    import helper as _helper

FILES = Path(__file__).resolve().parent / 'script_root_files.txt'
INCOMPLETE_CODE = 'SCRIPT_ROOT_INCOMPLETE'
NOT_TRUSTED_CODE = 'SCRIPT_ROOT_NOT_TRUSTED'
BUILD_SCRIPT = 'fleet-controller/bin/fleet-script-root-build.sh'
DRIVERS_NAME = 'FLEET_BOARD_DRIVERS'
DEFAULT_DRIVERS = 'linear'  # `pusher.DEFAULT_DRIVERS`
REQUIRES = Path(__file__).resolve().parent.parent / 'requires.tsv'
PIPELINE = 'ticket-auto-pipeline'
VERSION_FILE = 'pipeline-version'  # written by the build script
# Three plain numbers. ASCII digits only and at most nine a part.
_VERSION = re.compile(r'([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})')
TABLE_STEPS = 'steps'  # `phase_dispatch` loads the steps from this list
AGENT_PREFIX = 'ticket-auto-pipeline:'
_PLAIN_NAME = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')
_COMMENT = re.compile(r'^\s*\x23')  # a line that starts with a hash
# How many names a message lists before it says "and N more".
_SHOWN = 8


# ── What the root must hold ───────────────────────────────────────────────

def listed_files(path=None):
    """The paths of `script_root_files.txt`, in file order. [] when the
    file cannot be read."""
    try:
        lines = Path(path or FILES).read_text().splitlines()
    except OSError:
        return []
    return [line.strip() for line in lines
            if line.strip() and not _COMMENT.match(line)]


def _table_names(node, scripts, agents):
    if isinstance(node, dict):
        script = node.get('script')
        if isinstance(script, str) and script.endswith('.sh'):
            scripts.add(script)
        agent = node.get('agent')
        if isinstance(agent, str) and agent.startswith(AGENT_PREFIX):
            agents.add(agent[len(AGENT_PREFIX):])
        for value in node.values():
            _table_names(value, scripts, agents)
    elif isinstance(node, list):
        for value in node:
            _table_names(value, scripts, agents)


def table_files(root):
    """The files the root's own dispatch table names: `lib/<script>` and
    `agents/<agent>.md`. [] when the table cannot be read (the table itself
    is on the list, so a missing one is reported there)."""
    table = Path(root) / _helper.DISPATCH_TABLE_IN_ROOT
    try:
        data = json.loads(table.read_text())
    except (OSError, ValueError, RecursionError):
        return []
    scripts, agents = set(), set()
    _table_names(data, scripts, agents)
    return ([f'lib/{name}' for name in sorted(scripts)
             if _PLAIN_NAME.match(name)]
            + [f'agents/{name}.md' for name in sorted(agents)
               if _PLAIN_NAME.match(name)])


def table_problem(root):
    """One text when the root's dispatch table is there and fleetd could
    load no step from it: it is not valid JSON, or it is JSON of another
    shape (not an object with a `steps` list that holds a step). Else None.
    A missing table is reported by the list."""
    table = Path(root) / _helper.DISPATCH_TABLE_IN_ROOT
    try:
        if not table.is_file() or table.is_symlink():
            return None
        data = json.loads(table.read_text())
    except (OSError, ValueError, RecursionError):
        return f'{_helper.DISPATCH_TABLE_IN_ROOT} (not valid JSON)'
    steps = data.get(TABLE_STEPS) if isinstance(data, dict) else None
    if not isinstance(steps, list) or not steps:
        return (f'{_helper.DISPATCH_TABLE_IN_ROOT} (valid JSON, but not a '
                f'dispatch table: no list of steps)')
    return None


def driver_names(environ=None):
    """The configured board driver names. An unset and an empty setting are
    both `linear`: `outbox-drain.sh` reads an empty value as its default
    (`pusher.py` reads it as no driver; the check takes the larger set). A
    value that is not empty and yields no name (` , `) is no driver here,
    as it is there: `outbox-drain.sh` takes its default only for an empty
    value, finds no script for a name made of spaces and skips it, and
    `pusher.py` drops it. So nothing is asked for and nothing is refused."""
    env = os.environ if environ is None else environ
    raw = env.get(DRIVERS_NAME) or DEFAULT_DRIVERS
    return [part.strip() for part in raw.split(',') if part.strip()]


def driver_files(environ=None):
    """`lib/board-drivers/<name>.sh` for every configured board driver
    whose name is a plain name."""
    return [f'lib/board-drivers/{name}.sh' for name in driver_names(environ)
            if _PLAIN_NAME.match(name)]


def driver_problem(environ=None):
    """One text when a configured driver name is not a plain name (no file
    can be checked for it), else None. Names the setting and how many, never
    the value."""
    bad = [name for name in driver_names(environ)
           if not _PLAIN_NAME.match(name)]
    if not bad:
        return None
    return (f'{DRIVERS_NAME} ({len(bad)} driver name(s) that are not a '
            f'plain name: letters, digits, dot, dash and underscore only)')


# ── How old the root may be ───────────────────────────────────────────────

def _version(text):
    match = _VERSION.fullmatch(str(text).strip())
    return tuple(int(part) for part in match.groups()) if match else None


def minimum_version(path=None):
    """The `ticket-auto-pipeline` minimum of fleet-controller's
    `requires.tsv`, as text. None when the file cannot be read, has no such
    line, or its last such line does not hold three numbers. The one place
    that reads it for the script root."""
    try:
        lines = Path(path or REQUIRES).read_text().splitlines()
    except (OSError, ValueError):
        return None
    found = None
    for line in lines:
        parts = line.split('\t')
        if len(parts) >= 2 and parts[0].strip() == PIPELINE:
            found = parts[1].strip()
    return found if found and _version(found) is not None else None


NO_MINIMUM = ('requires.tsv (it names no ticket-auto-pipeline minimum, so '
              'the age of the folder cannot be told)')


def source_problem(version, path=None):
    """Why a pipeline of `version` cannot be the source of a root, as one
    text, or None when it is at or above the minimum. No readable minimum
    and a version that is not three numbers are both a refusal: neither
    passes open."""
    minimum = minimum_version(path)
    if minimum is None:
        return NO_MINIMUM
    have = _version(version)
    if have is None:
        return (f'the source\'s version is not three numbers, so it cannot '
                f'be compared with the minimum {minimum}')
    if have < _version(minimum):
        return (f'the source is {PIPELINE} {str(version).strip()}; this '
                f'fleet-controller needs {minimum} or later '
                f'(requires.tsv): the older scripts would still read the '
                f'home folder when run from the root. Update the pipeline, '
                f'or name a newer folder with --from')
    return None


def version_problem(root, path=None):
    """One text when the age of the root cannot be told or is too old:
    `requires.tsv` names no readable minimum, the root does not say which
    pipeline version it was built from, or it says one below the minimum.
    Else None."""
    minimum = minimum_version(path)
    if minimum is None:
        return NO_MINIMUM
    marker = Path(root) / VERSION_FILE
    try:
        if marker.is_symlink() or not marker.is_file():
            raise OSError
        text = marker.read_text().strip()
    except (OSError, ValueError):
        return (f'{VERSION_FILE} (the build script writes it last; without it '
                f'the age of the folder cannot be told)')
    if _version(text) is None:
        return f'{VERSION_FILE} (it does not hold a version)'
    if _version(text) < _version(minimum):
        return (f'{VERSION_FILE} (the folder was built from '
                f'{PIPELINE} {text}; this fleet-controller needs '
                f'{minimum} or later)')
    return None


def needed_files(root, environ=None):
    """Every path the root must hold, each once, in a fixed order."""
    out = []
    for name in (listed_files() + table_files(root)
                 + driver_files(environ)):
        if name not in out:
            out.append(name)
    return out


def script_root_missing(root, environ=None):
    """The needed paths that are not a regular file in `root`. A symbolic
    link does not count as the file."""
    missing = []
    for name in needed_files(root, environ):
        path = Path(root) / name
        try:
            found = path.is_file() and not path.is_symlink()
        except OSError:
            found = False
        if not found:
            missing.append(name)
    for problem in (table_problem(root), driver_problem(environ),
                    version_problem(root)):
        if problem:
            missing.append(problem)
    if not listed_files():
        missing.insert(0, 'the list fleetd/script_root_files.txt (not '
                          'readable, so nothing can be checked)')
    return missing


def _some(names):
    text = ', '.join(names[:_SHOWN])
    if len(names) > _SHOWN:
        text += f' (and {len(names) - _SHOWN} more)'
    return text


def incomplete_refusal(environ=None):
    """(code, setting, message) when the configured script root is usable
    as a folder and lacks a needed file, else None. Asked after
    `helper.script_root_refusal`. The message names files inside the root
    and the setting, never the setting's value."""
    try:
        root = _helper.configured_root(environ)
        if root is None or _helper.script_root_problem(environ) is not None:
            return None
        missing = script_root_missing(root, environ)
    except Exception as exc:  # noqa: BLE001 - a check that cannot run is
        # a refusal: an unchecked root is what this check exists to stop.
        missing = [f'the check itself ({type(exc).__name__})']
    if not missing:
        return None
    return (INCOMPLETE_CODE, _helper.SCRIPT_ROOT_SETTING,
            f'{_helper.SCRIPT_ROOT_SETTING} is set and the folder it names '
            f'does not hold every pipeline file control reads; missing: '
            f'{_some(missing)}. No other folder is looked at. Build the '
            f'folder with {BUILD_SCRIPT}')


# ── Who can change the root ───────────────────────────────────────────────

def _real(path):
    return os.path.realpath(str(path))


def _inside(path, zone):
    return path == zone or path.startswith(zone.rstrip('/') + '/')


def worker_zones(environ=None):
    """[(what, real path)]: the folders a worker writes by design."""
    env = os.environ if environ is None else environ
    zones = []

    def add(what, value):
        if value and os.path.isabs(str(value)):
            zones.append((what, _real(value)))

    if _helper.two_user():
        # Two users: `HOME` is control's own home. The worker's is in the
        # user database, under the user id the deployment file names. A
        # user id with no entry there raises (`trust_refusal` refuses).
        add("the workers' home folder", _helper.worker_home())
    else:
        add("the workers' home folder", env.get('HOME') or str(Path.home()))
    add('the fleetd workspace', env.get('FLEETD_WORKSPACE') or os.getcwd())
    add('the worker exchange directory', env.get('FLEET_WORKER_EXCHANGE_DIR'))
    add('REPOS_ROOT', env.get('REPOS_ROOT'))
    add('the pipeline log directory', env.get('FLEET_PIPELINE_LOG_DIR'))
    return zones


def temp_folders(environ=None):
    """[(what, real path)]: the temporary folders, which any user writes."""
    env = os.environ if environ is None else environ
    zones = []
    for value in ('/tmp', '/var/tmp', '/dev/shm', env.get('TMPDIR'),
                  env.get('TICKET_TMP_DIR'), tempfile.gettempdir()):
        if value and os.path.isabs(str(value)):
            item = ('a temporary folder', _real(value))
            if item not in zones:
                zones.append(item)
    return zones


def _owner_problem(st, uid):
    if st.st_uid not in (uid, 0):
        return 'is owned by another user'
    if st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
        return 'can be written by its group or by others'
    return None


def script_root_trust_problems(root, environ=None, uid=None, zones=None,
                               parents_below=None):
    """Every reason found, as short texts; [] for a root no rule objects
    to. Paths inside the root are named relative to it; a parent is named
    by how many levels above the root it is, never by its path.

    Rules: the root and every parent folder is owned by fleetd's user or by
    root and has no group or other write bit; the root is not inside a
    folder a worker writes by design (the workers' home, the fleetd
    workspace, the exchange directory, `REPOS_ROOT`, the pipeline log
    directory) or a temporary folder; everything in it is a folder or a
    regular file (no symbolic link), with the same owner and mode rule.

    `uid`, `zones` (replaces both zone lists) and `parents_below` (parents
    at or above this folder are not looked at) are for the tests.
    """
    try:
        return _trust_problems(Path(root), environ, uid, zones,
                               parents_below)
    except LookupError:
        # helper.worker_home: two users, and the worker's user id has no
        # entry in the user database.
        return ["the worker's user has no home folder in the user database, "
                'so the folder cannot be shown to be outside it']
    except Exception as exc:  # noqa: BLE001 - warn-only: never stops a start
        return [f'the check could not run ({type(exc).__name__})']


def _trust_problems(root, environ, uid, zones, parents_below):
    uid = os.geteuid() if uid is None else uid
    found = []
    real = _real(root)
    if real != str(root).rstrip('/'):
        found.append('a symbolic link is part of its path')
    if zones is None:
        zones = worker_zones(environ) + temp_folders(environ)
    for what, zone in zones:
        text = f'it is inside {what}'
        # One text per kind of place: a temporary folder inside another one
        # (TMPDIR=/dev/shm/x) is two zones and one thing to say.
        if _inside(real, zone) and text not in found:
            found.append(text)
    stop = _real(parents_below) if parents_below is not None else None
    level, here = 0, real
    while True:
        if stop is not None and _inside(stop, here):
            break
        problem = _owner_problem(os.lstat(here), uid)
        if problem:
            name = ('the folder itself' if level == 0 else
                    f'the parent folder {level} level(s) above it')
            found.append(f'{name} {problem}')
        parent = os.path.dirname(here)
        if parent == here:
            break
        level, here = level + 1, parent
    unread = []
    # One user: a folder the walk cannot read is skipped, as before. Two
    # users: it is a reason, because nothing in it was judged.
    for folder, dirs, files in os.walk(
            real, followlinks=False,
            onerror=unread.append if _helper.two_user() else None):
        for name in sorted(dirs) + sorted(files):
            path = os.path.join(folder, name)
            rel = os.path.relpath(path, real)
            try:
                st = os.lstat(path)
            except OSError:
                continue  # gone since the folder was listed
            if stat.S_ISLNK(st.st_mode):
                found.append(f'{rel} is a symbolic link')
            elif not (stat.S_ISDIR(st.st_mode) or stat.S_ISREG(st.st_mode)):
                found.append(f'{rel} is not a regular file')
            else:
                problem = _owner_problem(st, uid)
                if problem:
                    found.append(f'{rel} {problem}')
    for error in unread:
        rel = os.path.relpath(getattr(error, 'filename', None) or real, real)
        found.append(f'{rel} cannot be read, so nothing in it was checked')
    return found


def script_root_trust_problem(root, **options):
    """The first reason a worker could change `root`, with a count of the
    others, or None."""
    found = script_root_trust_problems(root, **options)
    if not found:
        return None
    if len(found) == 1:
        return found[0]
    return f'{found[0]} (and {len(found) - 1} more)'


def trust_warning(environ=None):
    """The one warning line for a configured, usable root, or None. Names
    the setting, never its value."""
    try:
        root = _helper.configured_root(environ)
        if root is None:
            return None
        problem = script_root_trust_problem(root, environ=environ)
    except Exception as exc:  # noqa: BLE001 - warn-only
        problem = f'the check could not run ({type(exc).__name__})'
    if problem is None:
        return None
    return (f'{_helper.SCRIPT_ROOT_SETTING}: a worker could change the '
            f'folder it names: {problem}. This is a warning in this '
            f'version; fleetd and its workers are one Linux user, so the '
            f'folder is not protected in any case')


def trust_refusal(environ=None):
    """`(code, setting, message)` in a two-user deployment whose configured,
    usable root a worker could change, else None: with one user (the
    warning stands), with the setting unset, and for a root no rule
    objects to. A check that cannot run refuses. Names the setting, never
    its value."""
    if not _helper.two_user():
        return None
    try:
        root = _helper.configured_root(environ)
        if root is None or _helper.script_root_problem(environ) is not None:
            return None
        problem = script_root_trust_problem(root, environ=environ)
    except Exception as exc:  # noqa: BLE001 - an unchecked root is refused
        problem = f'the check could not run ({type(exc).__name__})'
    if problem is None:
        return None
    return (NOT_TRUSTED_CODE, _helper.SCRIPT_ROOT_SETTING,
            f'{_helper.SCRIPT_ROOT_SETTING} is set and the worker user '
            f'could change the folder it names: {problem}. In a two-user '
            f'deployment the folder, everything in it and every folder '
            f'above it must belong to root or to fleetd\'s own user, with '
            f'no group or other write bit, outside every folder a worker '
            f'writes')


def stamp_files(path):
    """The `files` of a sync stamp (`hooks/sync-contract.sh`): plain
    relative paths only. [] when the stamp cannot be read."""
    try:
        files = json.loads(Path(path).read_text()).get('files')
    except (OSError, ValueError, AttributeError):
        return []
    if not isinstance(files, list):
        return []
    return [name for name in files
            if isinstance(name, str) and name and not name.startswith('/')
            and '..' not in name.split('/') and '\n' not in name]


def main(argv=None):
    """`script_root.py check <folder>`: one missing path per line, exit 1
    when a file is missing (the build script's last step). `script_root.py
    files`: the listed paths. `script_root.py minimum`: the pipeline
    version this fleet-controller needs (nothing when `requires.tsv` names
    none). `script_root.py source-version <version>`: exit 1 with the reason
    on stdout when no minimum can be read, the version is not three numbers
    or it is below the minimum, else 0. `script_root.py stamp-files
    <stamp>`: the files a sync stamp lists (the build script's check of
    the copy), exit 1 when there is none."""
    args = list(sys.argv[1:] if argv is None else argv)
    if args == ['files']:
        print('\n'.join(listed_files()))
        return 0
    if args == ['minimum']:
        minimum = minimum_version()
        if minimum:
            print(minimum)
        return 0
    if len(args) == 2 and args[0] == 'source-version':
        problem = source_problem(args[1])
        if problem:
            print(problem)
        return 1 if problem else 0
    if len(args) == 2 and args[0] == 'stamp-files':
        names = stamp_files(args[1])
        print('\n'.join(names))
        return 0 if names else 1
    if len(args) == 2 and args[0] == 'check':
        missing = script_root_missing(args[1])
        for name in missing:
            print(name)
        return 1 if missing else 0
    print('usage: script_root.py check <folder> | files | minimum | '
          'source-version <version> | stamp-files <stamp>',
          file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main())
