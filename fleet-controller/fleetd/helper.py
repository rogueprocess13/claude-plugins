"""The one call point for the helper processes fleetd starts, and the one
lookup of the folder their scripts are in.

A helper is a script or tool fleetd runs and waits for (a gate check, the
preamble, `gh`); a worker is not a helper (`spawn_backend.py` starts those).

    run_helper(helper_id, argv, **options)
        `subprocess.run(argv, **options)`, after a look at the helper's row
        in `helpers.tsv`. Every option is handed on as given: no time limit
        is added, no text mode, no extra process is started.
    run_helper_group(helper_id, start, env)
        For the two sites that start a process group themselves: looks up
        the row and calls `start(env)`.
    script_lib_dir()
        The folder that holds the pipeline's lib scripts, in today's order.
    environ_with(names)
        fleetd's own environment plus the names a call site sets: the `env`
        of a helper that needs more than it would inherit. With
        `worker_env.py` this is the only module that may copy fleetd's
        whole environment (`tests/test_helper_env_static.py`).
    text_arg(value)
        A value as one argument of a fixed `bash -c` text.

`helpers.tsv` has one row per helper id. A call with an id that has no row
still runs (in `narrow` mode with no credential) and prints one warning line
per id. With `FLEETD_HELPER_STRICT=1` (tests only) it raises `UnknownHelper`.

`FLEET_SCRIPT_ROOT` (default unset: nothing here changes anything). Set to a
folder laid out like the synced skills folder (`lib/`, `ticket-flow/`,
`ticket-detect-resume/`):

  - `script_lib_dir()` is `<root>/lib` and no other place is looked at;
  - every helper started through this module gets `CLAUDE_SKILLS_LIB` set to
    `<root>/lib`, whatever fleetd's own environment says, because the scripts
    find their sibling files through that name.

Every fleetd module starts its helpers here, so with the setting set each
helper except the shared-scripts check (`lib_sync`, which is not told the
root) has the root's lib folder as `CLAUDE_SKILLS_LIB`, and each lookup of
a pipeline script by fleetd answers inside the root.

fleet-controller's own scripts (`fleet-detect.sh`, `fleet-dispatch.sh`,
`fleet-reconcile.sh`, `fleet-feedback.sh`, `fleet-notify.sh`,
`run-score-export.sh` and the libraries they load) are not in the root:
fleetd runs them from its own install folder. Since 0.100.0 each of their
lookups of a pipeline file tests the setting itself and, when it is set,
reads the root only (`fleet_script_root_lib` in `lib/fleet-config.sh`); a
file that is not in the root is one stderr line and that lookup's own "not
found" branch, never another folder. They get the setting because a helper
inherits fleetd's environment.

Since 0.101.0 the setting covers every pipeline file control reads, and
"complete" means exactly that: pipeline files only.

  - The root is built by a person with `bin/fleet-script-root-build.sh` (the
    synced skills layout plus `lib/board-drivers/`, `agents/` and
    `mcp/playwright.json`), never by fleetd, and again after each pipeline
    update: nothing compares the root with the installed pipeline.
  - At start fleetd refuses a root that lacks a file control looks up by
    name (`script_root.incomplete_refusal`, code `SCRIPT_ROOT_INCOMPLETE`)
    and prints one warning when a worker could change the root
    (`script_root.script_root_trust_problem`; warn only, no setting).
  - The agent files and the Playwright MCP definition, which fleetd read
    from the installed plugin, are read from the root.

Not covered, by design or left to a later phase:

  - a worker never gets the setting (`worker_env._NEVER_INHERITED`) and runs
    the home copy of the pipeline's scripts, so fleetd and a worker can run
    two versions of one script and read two copies of
    `ticket-flow/workflow.json` until the root is built again;
  - fleetd still runs the shared-scripts check (`lib_sync`), unchanged and
    not told the root: its subject is the home copy the workers run, and
    it is fleet-controller's own script. It stops when workers are a second
    Linux user;
  - fleetd's own install folder and `bin/fleetd-start.sh`'s lookup of it,
    the tools found through `PATH`, `BASH_ENV`/`ENV` in a helper's
    environment, hooks, and `fleet-env-check.sh`'s own rows about the home
    folder and the install record;
  - the installed pipeline's version, which `control_state` reads from the
    install record for `PIPELINE_TOO_OLD` and the env check's
    `PLUGIN_REQUIRES` row (it is what the workers run);
  - `FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG`, a file a person names, still
    wins over the root's `mcp/playwright.json`;
  - a `lib_dir` a caller hands a site in code (tests do) still wins.

It is a layout step, not a protection: fleetd and its workers are one Linux
user, so a worker can write the folder the setting names as easily as any
other. A later step points the setting at a folder workers cannot write.

The table lookup and the warning are bookkeeping. Outside strict mode they
never raise and never stop or delay a helper.

With `FLEET_CONTROL_STATE_DIR` set, the names (never a value) of each
helper's environment are kept in `<control directory>/helper-env-report.json`
(`worker_env.py`, kind helper). Best-effort: the names are noted in memory
before the start, the file is written after the helper has ended and only
when a name is new, and no failure of either reaches the caller. Unset: no
note, no file.

`FLEET_HELPER_ENV_MODE` (two-user-split P5) decides what a helper gets:

  inherit   (default; an unknown value too, with one line) what its call site
            gives it, as before: the same object, nothing copied or dropped.
  narrow    a fixed `PATH`, the setting names, the names and the credential
            groups of the helper's own table row, and nothing else
            (`worker_env.narrow_helper_env`). `CLAUDE_SKILLS_LIB` is set by
            fleetd. An id with no row gets no credential and no name of its
            own. Two rows get one name more: `fleet-env-check` is told that
            it runs narrowed, and `ticket-preamble` which `claude` to ask
            for its version.

A deployment file that says two users, or that is bad, forces `narrow`
whatever the setting says (`use_deployment`): `PATH` is then the file's
`control_path` and `HOME` the home of fleetd's own user. In `narrow` one
stderr line per helper id names what was dropped (names only), and an
environment that cannot be built stops that helper with an `OSError`, as
for a helper that cannot start: it never runs with the whole environment.

Stdlib only.
"""

import os
import pwd
import re
import subprocess
import sys
from pathlib import Path

SCRIPT_ROOT_SETTING = 'FLEET_SCRIPT_ROOT'
SKILLS_LIB_NAME = 'CLAUDE_SKILLS_LIB'
STRICT_NAME = 'FLEETD_HELPER_STRICT'
# `control_state.CONTROL_SETTING`; read here by name so that a helper start
# with the setting unset imports nothing.
_CONTROL_SETTING = 'FLEET_CONTROL_STATE_DIR'

TABLE = Path(__file__).resolve().parent / 'helpers.tsv'
COLUMNS = ('id', 'script', 'zone', 'groups', 'extra_names', 'cwd',
           'timeout', 'reads', 'writes')
ZONES = ('control', 'worker-step')

_PLUGINS_DIR = Path(__file__).resolve().parent.parent.parent
_REPO_LIB = _PLUGINS_DIR / 'ticket-auto-pipeline' / 'lib'


class UnknownHelper(KeyError):
    """A helper id with no row in `helpers.tsv` (strict mode only)."""


# ── The table ─────────────────────────────────────────────────────────────

_rows_cache = None
_warned = set()
# Spelled this way because one fleetd test reserves the quoted hash
# character for the dispatch position format in `phase_dispatch.py`.
_COMMENT = chr(0x23)


def read_table(path=None):
    """{helper id: {column: value}} from `helpers.tsv`. Raises `ValueError`
    on a malformed line; the table test runs this."""
    rows = {}
    for number, line in enumerate(
            Path(path or TABLE).read_text().splitlines(), 1):
        if not line.strip() or line.startswith(_COMMENT):
            continue
        parts = line.split('\t')
        if len(parts) != len(COLUMNS):
            raise ValueError(f'helpers.tsv line {number}: {len(parts)} '
                             f'columns, expected {len(COLUMNS)}')
        row = dict(zip(COLUMNS, parts))
        if row['id'] in rows:
            raise ValueError(f'helpers.tsv line {number}: duplicate id '
                             f'{row["id"]}')
        rows[row['id']] = row
    return rows


def _say(text):
    """One line on stderr. A stderr that is closed or cannot be written
    stops nothing."""
    try:
        print(text, file=sys.stderr)
    except Exception:  # noqa: BLE001 - a warning never stops a helper
        pass


def _without_row(one=False):
    """What happens to a helper whose row is not known, in words."""
    if helper_env_mode()[0] == MODE_NARROW:
        return ('gets' if one else 'get') + ' no credential and no name ' \
            'of ' + ('its' if one else 'their') + ' own (narrow mode)'
    return 'runs as its call site asks' if one \
        else 'run as their call sites ask'


def _rows():
    global _rows_cache
    if _rows_cache is None:
        try:
            rows = read_table()
        except Exception as exc:  # noqa: BLE001 - a table that cannot be
            # read stops no helper. The cache is set before the line is
            # printed, so the read and the line happen once.
            _rows_cache = {}
            _say(f'fleetd: helpers.tsv not usable ({type(exc).__name__}); '
                 f'helpers {_without_row()}')
        else:
            _rows_cache = rows
    return _rows_cache


def row(helper_id):
    """The table row of `helper_id`, or None. An id with no row is one
    stderr line per id for the life of the process; in strict mode it
    raises `UnknownHelper`."""
    found = _rows().get(helper_id)
    if found is not None:
        return found
    if os.environ.get(STRICT_NAME) == '1':
        raise UnknownHelper(helper_id)
    if helper_id not in _warned:
        _warned.add(helper_id)
        _say(f'fleetd: helper {helper_id!r} has no row in helpers.tsv; '
             f'it {_without_row(one=True)}')
    return None


def _note(helper_id):
    """The bookkeeping of one helper start: the table lookup and, for an
    id with no row, the warning. Raises `UnknownHelper` in strict mode and
    nothing else, ever."""
    try:
        row(helper_id)
    except UnknownHelper:
        raise
    except Exception:  # noqa: BLE001 - bookkeeping never stops a helper
        pass


def id_for_argv(argv):
    """The helper id of a `bash <path>/<name>.sh ...` call: `<name>`. None
    for any other shape (the caller then makes no table lookup)."""
    try:
        if len(argv) >= 2 and argv[0] == 'bash':
            name = os.path.basename(str(argv[1]))
            if name.endswith('.sh') and len(name) > 3:
                return name[:-3]
    except (TypeError, IndexError):
        pass
    return None


# ── The script root ───────────────────────────────────────────────────────

def configured_root(environ=None):
    """The folder `FLEET_SCRIPT_ROOT` names, or None when it is unset or
    empty. Not checked here: `script_root_problem` is the start-up check,
    and a root that is not usable means "script not found" at every site,
    never a look at another place."""
    env = os.environ if environ is None else environ
    value = env.get(SCRIPT_ROOT_SETTING) or ''
    return Path(value) if value else None


def script_root_problem(environ=None):
    """Why the configured script root cannot be used, as a short text, or
    None when the setting is unset or usable."""
    env = os.environ if environ is None else environ
    value = env.get(SCRIPT_ROOT_SETTING) or ''
    if not value:
        return None
    if not os.path.isabs(value):
        return 'not an absolute path'
    root = Path(value)
    try:
        if not root.is_dir():
            return 'not a directory'
        # Stricter of the two choices: a root reached through a link is
        # refused, not resolved. What the path names can then not change
        # between the start and a later lookup by a link being re-pointed.
        # The path must also be written plainly (no `.` or `..` part), so
        # the text every lookup joins onto is the place that was checked.
        if os.path.realpath(value) != (value.rstrip('/') or '/'):
            return 'a symbolic link, . or .. is part of the path'
        for folder in ROOT_FOLDERS:
            if (root / folder).is_symlink():
                return f'{folder} is a symbolic link'
            if not (root / folder).is_dir():
                return f'no {folder} folder in it'
        if not (root / DISPATCH_TABLE_IN_ROOT).is_file():
            return f'no {DISPATCH_TABLE_IN_ROOT} in it'
    except OSError:
        return 'cannot be read'
    return None


REFUSAL_CODE = 'SCRIPT_ROOT_UNUSABLE'
# What a usable root holds: the layout of the synced skills folder.
ROOT_FOLDERS = ('lib', 'ticket-flow', 'ticket-detect-resume')
DISPATCH_TABLE_IN_ROOT = os.path.join('ticket-flow', 'dispatch-table.json')

def script_root_refusal(environ=None):
    """(code, setting, message) when the configured script root cannot be
    used, else None. The message names the setting and never its value."""
    problem = script_root_problem(environ)
    if problem is None:
        return None
    return (REFUSAL_CODE, SCRIPT_ROOT_SETTING,
            f'{SCRIPT_ROOT_SETTING} is set and cannot be used ({problem}); '
            f'it must name an absolute folder, written plainly and reached '
            f'through no symbolic link, that holds lib/, ticket-flow/ (with dispatch-table.json) '
            f'and ticket-detect-resume/')


def script_lib_dir(environ=None, repo_fallback=None):
    """The folder that holds ticket-auto-pipeline's lib scripts.

    `FLEET_SCRIPT_ROOT` set: `<root>/lib`, and nothing else is looked at.
    Unset, the order of `phase_dispatch.ticket_auto_lib_dir` as it was:
    `CLAUDE_SKILLS_LIB`; the synced `~/.claude/skills/lib` when it exists;
    the `lib` of the folder `plugin_root.plugin_root` names; the checkout
    layout (`repo_fallback`).
    """
    env = os.environ if environ is None else environ
    root = configured_root(env)
    if root is not None:
        return root / 'lib'
    named = env.get(SKILLS_LIB_NAME)
    if named:
        return Path(named)
    installed = Path.home() / '.claude' / 'skills' / 'lib'
    if installed.is_dir():
        return installed
    try:
        from fleetd import plugin_root as _plugin_root_mod
        found = _plugin_root_mod.plugin_root('ticket-auto-pipeline')
    except Exception:  # noqa: BLE001 - the lookup never stops a caller
        found = None
    if found and (Path(found) / 'lib').is_dir():
        return Path(found) / 'lib'
    return Path(repo_fallback) if repo_fallback is not None else _REPO_LIB


def script_lib_dir_text(environ=None):
    """The lib folder as two older call sites read it: `CLAUDE_SKILLS_LIB`
    when the name is set, the empty string included (the lookup then fails,
    as it always did), else the literal `~/.claude/skills/lib`, existing or
    not. With `FLEET_SCRIPT_ROOT` set: `<root>/lib`."""
    env = os.environ if environ is None else environ
    root = configured_root(env)
    if root is not None:
        return str(root / 'lib')
    return env.get(SKILLS_LIB_NAME,
                   os.path.expanduser('~/.claude/skills/lib'))


def helper_env(env, environ=None):
    """The environment a helper is started with.

    `FLEET_SCRIPT_ROOT` unset: `env` itself, the same object, None
    included. Set: a copy of `env` (of fleetd's own environment when `env`
    is None) with `CLAUDE_SKILLS_LIB` set to `<root>/lib`.
    """
    own = os.environ if environ is None else environ
    root = configured_root(own)
    if root is None:
        return env
    out = dict(own if env is None else env)
    out[SKILLS_LIB_NAME] = str(root / 'lib')
    return out


def environ_with(names=None):
    """fleetd's own environment plus `names`, as a new dict: the `env` of a
    helper whose call site sets names of its own. A later value wins, and a
    value is kept as given (`None` included), as `{**os.environ, ...}` did.
    Built by `worker_env.build_env` for the helper kind. Nothing is dropped
    here: in `narrow` mode the call point narrows it at the start."""
    from fleetd import worker_env
    return worker_env.build_env(worker_env.KIND_HELPER,
                                worker_env.MODE_INHERIT, os.environ,
                                names, None)


# ── The narrowed environment (two-user-split P5) ──────────────────────────

MODE_INHERIT = 'inherit'
MODE_NARROW = 'narrow'
HELPER_MODE_SETTING = 'FLEET_HELPER_ENV_MODE'
# Names `narrow` gives one row each. `inherit` never sets them, so a script
# that reads one does there what it always did.
NARROWED_NAME = 'FLEET_HELPER_NARROWED'
CLAUDE_PATH_NAME = 'FLEET_HELPER_CLAUDE'
# Two users only: the program a script opens a worker's file with
# (`zone_io.py`, called by `lib/worker-zone.sh`).
ZONE_TOOL_NAME = 'FLEET_ZONE_TOOL'
# The tools control's scripts need on the fixed PATH. `gitnexus` is looked
# for under GITNEXUS_BIN when that is set, as gitnexus-refresh.sh does.
_TOOLS = ('bash', 'git', 'jq', 'python3', 'gh', 'curl', 'gitnexus')  # git-ok: names looked up on PATH, runs nothing
_NAME_SHAPE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]{0,127}$')

# What the deployment file said: None, or (the PATH it names or '',).
_forced = None
# The worker's user id of a two-user deployment file, when it names one.
_worker_uid = None
# helper id -> the dropped names already printed.
_said_dropped = {}
_mode_said = False


class HelperEnvError(OSError):
    """A narrowed environment could not be built: the helper is not
    started. An `OSError`, so a call site treats it as any other helper
    that cannot start."""


def use_deployment(deployment):
    """Take the deployment file's answer (`assurance.Deployment`). Two
    users, or a bad file (which counts as two): `narrow` from now on."""
    global _forced, _worker_uid
    if deployment.two_user:
        _forced = (os.pathsep.join(deployment.data.get('control_path') or ()),)
        uid = deployment.data.get('worker_uid')
        _worker_uid = uid if isinstance(uid, int) \
            and not isinstance(uid, bool) else None


def two_user():
    """True once `use_deployment` saw a two-user deployment file, or a bad
    one (which counts as two). The one place fleetd's other modules ask
    (two-user-split P7); never read from the environment."""
    return _forced is not None


def worker_home():
    """The home folder of the worker's user in a two-user deployment, from
    the user database. '' with one user and for a bad file that names no
    worker. Raises `LookupError` when the file names a worker whose user id
    has no usable entry there: a caller that needs the folder to rule it out
    must refuse, never go on as if the worker had no home."""
    if _worker_uid is None:
        return ''
    try:
        home = pwd.getpwuid(_worker_uid).pw_dir or ''
    except (KeyError, OverflowError, OSError):
        home = ''
    if not os.path.isabs(home):
        raise LookupError('the worker user has no home folder in the user '
                          'database')
    return home


def reset_for_test():
    global _forced, _mode_said, _worker_uid
    _forced = None
    _worker_uid = None
    _mode_said = False
    _said_dropped.clear()


def helper_env_mode():
    """`(mode, valid)` in effect. The default is written out in this one
    call so that the settings catalog's drift test can read it."""
    raw = os.environ.get('FLEET_HELPER_ENV_MODE', 'inherit').strip()
    valid = raw in ('', MODE_INHERIT, MODE_NARROW)
    if _forced is not None or raw == MODE_NARROW:
        return MODE_NARROW, valid
    return MODE_INHERIT, valid


def _control_home():
    """The home of fleetd's own user, from the user database."""
    return pwd.getpwuid(os.geteuid()).pw_dir


def _announce_mode(mode, valid, path):
    """Once per fleetd life: an unknown value, and in `narrow` the needed
    tools the fixed PATH does not hold."""
    global _mode_said
    if _mode_said or (valid and mode == MODE_INHERIT):
        return
    _mode_said = True
    if not valid:
        _say(f'fleetd: {HELPER_MODE_SETTING} has an unknown value; helpers '
             f'get the {mode} environment (allowed: {MODE_INHERIT}, '
             f'{MODE_NARROW})')
    if mode == MODE_NARROW:
        import shutil
        missing = [t for t in _TOOLS if shutil.which(
            (t == 'gitnexus' and os.environ.get('GITNEXUS_BIN')) or t,
            path=path) is None]
        if missing:
            _say(f'fleetd: helper environment narrow: not found on the '
                 f'fixed PATH: {" ".join(missing)}; a helper that needs one '
                 f'fails')


def _say_dropped(helper_id, dropped):
    """One line per helper id, and one more when a new name is dropped.
    Names only; a name that is not shaped like one is counted."""
    key = str(helper_id)
    new = set(dropped) - _said_dropped.setdefault(key, set())
    if not new:
        return
    _said_dropped[key].update(new)
    plain = sorted(n for n in new if _NAME_SHAPE.match(str(n)))
    other = len(new) - len(plain)
    _say(f'fleetd: helper environment narrow: {key} does not get: '
         + ' '.join(f'{n}({dropped[n]})' for n in plain)
         + (f' and {other} odd names' if other else ''))


def _claude_path(path):
    """The absolute path of the `claude` a helper may ask for its version,
    or ''. With one user it is the one fleetd's own PATH finds, so the
    answer is the one `inherit` gives; then `CLAUDE_BIN`, when that is the
    absolute path of a program and not a name or a command line. With two
    users only `path` is looked at: `CLAUDE_BIN` is the worker's program,
    which the worker may be able to replace, and control would run it. ''
    means no version in the log."""
    import shutil
    found = shutil.which('claude', path=path if _forced
                         else os.environ.get('PATH', os.defpath))
    if found and os.path.isabs(found):
        return found
    if _forced:
        return ''
    named = os.environ.get('CLAUDE_BIN', '')
    if os.path.isabs(named) and shutil.which(named):
        return named
    return ''


#: Two users: the spawner runs the network git of these helpers as the
#: worker, with the worker's own credentials (two-user-split P6), so the
#: helper itself gets none for it. `fleet-dispatch` keeps `github` for `gh`.
_WORKER_GIT = {'prescan-run': ('github', 'ssh-agent'),
               'gitnexus-refresh': ('github', 'ssh-agent'),
               'fleet-dispatch': ('ssh-agent',)}


def _groups(helper_id, groups):
    """The credential groups one helper gets in the deployment in effect."""
    if not _forced:
        return groups
    gone = _WORKER_GIT.get(helper_id, ())
    return ' '.join(g for g in groups.split() if g not in gone)


def _narrowed(helper_id, env, valid, set_lib=True):
    """The narrowed environment of one helper start. Raises
    `HelperEnvError` and nothing else."""
    try:
        from fleetd import worker_env
        found = (_rows().get(helper_id) or {}) if helper_id else {}
        path = (_forced[0] if _forced else '') or worker_env.HELPER_PATH
        source = os.environ if env is None else env
        out, dropped = worker_env.narrow_helper_env(
            source, found.get('extra_names', ''),
            _groups(helper_id, found.get('groups', '')),
            path=path, home=_control_home() if _forced else None)
        # Set by fleetd: the folder it runs the pipeline's scripts from.
        # The shared-scripts check is not told one.
        out.pop(SKILLS_LIB_NAME, None)
        if set_lib:
            out[SKILLS_LIB_NAME] = str(source.get(SKILLS_LIB_NAME)
                                       or script_lib_dir())
        out.pop(NARROWED_NAME, None)
        out.pop(CLAUDE_PATH_NAME, None)
        out.pop(ZONE_TOOL_NAME, None)
        if _forced:
            out[ZONE_TOOL_NAME] = str(
                Path(__file__).resolve().parent / 'zone_io.py')
        if helper_id == 'fleet-env-check':
            out[NARROWED_NAME] = (worker_env.HELPER_TWO_USER if _forced
                                  else '1')
        elif helper_id == 'ticket-preamble':
            claude = _claude_path(path)
            if claude:
                out[CLAUDE_PATH_NAME] = claude
    except Exception as exc:  # noqa: BLE001 - never the whole environment
        raise HelperEnvError(f'helper environment not built: '
                             f'{type(exc).__name__}') from None
    try:
        _announce_mode(MODE_NARROW, valid, path)
        _say_dropped(helper_id, dropped)
    except Exception:  # noqa: BLE001 - a line never stops a helper
        pass
    return out


def _child_env(helper_id, env, set_lib=True):
    """What one helper is started with, in the mode in effect; the names
    are noted for the report."""
    mode, valid = helper_env_mode()
    _report_note(helper_id, env, mode)
    if mode == MODE_NARROW:
        return _narrowed(helper_id, env, valid, set_lib)
    _announce_mode(mode, valid, '')
    return env


def narrow_problem():
    """'' when every helper gets a narrowed environment with the PATH the
    deployment file names, else a fixed code (the self-check's item
    `helper-env`)."""
    from fleetd import worker_env
    if helper_env_mode()[0] != MODE_NARROW:
        return 'HELPER_ENV_NOT_NARROW'
    rows = _rows()
    if not rows:
        return 'HELPER_TABLE_UNUSABLE'
    if any(worker_env.unknown_helper_groups(r['groups'])
           for r in rows.values()):
        return 'HELPER_ROW_NOT_TRACED'
    if not (_forced and _forced[0]):
        return 'CONTROL_PATH_NOT_DECLARED'
    return ''


def text_arg(value):
    """`value` as one argument of a fixed `bash -c` text, with the meaning
    `shlex.quote` gave it when such a text was built from values: nothing
    (`None`, the empty string) is the empty argument, and any other value
    must be a text (`TypeError` if not)."""
    if not value:
        return ''
    if not isinstance(value, str):
        raise TypeError(
            f'expected a text argument, not {type(value).__name__}')
    return value


# ── The names-only report ─────────────────────────────────────────────────

def _report_note(helper_id, env, mode=MODE_INHERIT):
    """Note the names of one helper's environment for the names-only
    report. Nothing with `FLEET_CONTROL_STATE_DIR` unset. Never raises and
    never waits."""
    try:
        if helper_id is None or not os.environ.get(_CONTROL_SETTING):
            return
        from fleetd import worker_env
        found = _rows().get(helper_id) or {}
        worker_env.note_helper(helper_id, env, os.environ,
                               found.get('extra_names', ''),
                               found.get('groups', ''), mode)
    except Exception:  # noqa: BLE001 - the report never stops a helper
        pass


def _report_flush():
    """Write the report when a name was new, after a helper has ended.
    Nothing with `FLEET_CONTROL_STATE_DIR` unset. Never raises."""
    try:
        if not os.environ.get(_CONTROL_SETTING):
            return
        from fleetd import control_state, worker_env
        if not worker_env.helper_report_pending():
            return
        if not control_state.split():
            return
        worker_env.flush_helper_report(control_state.control_root(''))
    except Exception:  # noqa: BLE001 - the report never stops a helper
        pass


# ── The call point ────────────────────────────────────────────────────────

def run_helper(helper_id, argv, **options):
    """Start one helper and wait for it: `subprocess.run(argv, **options)`.

    Raises what `subprocess.run` raises (`subprocess.TimeoutExpired`,
    `OSError`); the call sites catch them as before. The environment is the
    one `FLEET_HELPER_ENV_MODE` asks for: in `inherit` the caller's own.
    """
    _note(helper_id)
    if configured_root() is not None:
        options['env'] = helper_env(options.get('env'))
    env = _child_env(helper_id, options.get('env'))
    if env is not options.get('env'):
        options['env'] = env
    try:
        return subprocess.run(argv, **options)
    finally:
        _report_flush()


def run_helper_group(helper_id, start, env=None, apply_root=True):
    """For a site that starts a process group itself: look up the row of
    `helper_id` (None: no lookup) and return `start(env)`, where `env` is
    what `helper_env` makes of the caller's. `apply_root` False hands the
    caller's `env` on untouched in both layouts (the shared-scripts check,
    whose subject is the home copy)."""
    if helper_id is not None:
        _note(helper_id)
    env = helper_env(env) if apply_root else env
    env = _child_env(helper_id, env, set_lib=apply_root)
    try:
        return start(env)
    finally:
        _report_flush()


def _script_root_module():
    """`script_root.py`, also when this file runs as a script."""
    try:
        from fleetd import script_root
    except ImportError:
        import script_root
    return script_root


def main(argv=None, deployment_file=None):
    """`helper.py script-root`: one `code<TAB>setting<TAB>message` line when
    `FLEET_SCRIPT_ROOT` is set and cannot be used, or lacks a file control
    reads (the env check reads it). Prints nothing when it is unset or
    usable and complete. `helper.py script-root-trust`: the one warning
    line of `script_root.trust_warning`, or nothing. Exit 0 in every case,
    2 on a usage error.

    On a host with a two-user deployment file (read here from its fixed
    path, as fleetd's start does; `deployment_file` is for the tests) a
    folder the worker could change is a refusal of `script-root`
    (`script_root.trust_refusal`), not a warning, and `script-root-trust`
    prints nothing."""
    args = list(sys.argv[1:] if argv is None else argv)
    if args in (['script-root'], ['script-root-trust']):
        try:
            from fleetd import assurance
        except ImportError:
            import assurance
        deployment = assurance.load(
            deployment_file or assurance.DEPLOYMENT_FILE)
        use_deployment(deployment)
        # Run as a script this file is `__main__`, and `script_root` holds
        # its own copy of this module: tell that one too.
        other = getattr(_script_root_module(), '_helper', None)
        if other is not None and other.use_deployment is not use_deployment:
            other.use_deployment(deployment)
    if args == ['script-root-trust']:
        if two_user():
            return 0
        warning = _script_root_module().trust_warning()
        if warning is not None and script_root_refusal() is None:
            print(warning)
        return 0
    if args != ['script-root']:
        print('usage: helper.py script-root | script-root-trust',
              file=sys.stderr)
        return 2
    refusal = script_root_refusal()
    if refusal is None:
        refusal = _script_root_module().incomplete_refusal()
    if refusal is None:
        refusal = _script_root_module().trust_refusal()
    if refusal is not None:
        print('\t'.join(refusal))
    return 0


if __name__ == '__main__':
    sys.exit(main())
