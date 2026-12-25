"""`FLEET_CONTROL_FACTS`: the setting, its own minimum, its start checks.

Programme Phase 9 of the trusted control plane (control-recorded-facts,
design D1). The setting is `true` or `false`, default `false`, and fleetd
reads it once at start. This module answers three questions and reads
nothing else; it imports no ledger module, so a fleetd with the flag off
loads none.

    enabled(environ)        the setting is exactly `true`
    refusals(environ)       why fleetd must not start with the flag on
    own_command()           this process's command line, as those checks
                            read one
    home_lib_state()        is the home copy of `lib/control-facts.sh`
                            the pipeline's (a health and env-check row,
                            never a refusal)

With the flag off every function but `enabled` returns at once: no file is
read, nothing is printed, nothing changes.

The flag's own minimum. `fleet-controller/requires-flags.tsv` holds lines
`flag<TAB>plugin<TAB>version`. Only the flag-on checks here (and
`fleet-env-check.sh`, through this module, when the flag is on) read it.
The shared `requires.tsv` line is not raised for the flag: `script_root.py`
and `control_state.refusals` read that line with the flag off, so raising it
would refuse a start that has nothing to do with the flag.

Start refusals, flag on only (each one stderr line in `__main__`, exit 1):

    CONTROL_FACTS_NEEDS_PHASE_DISPATCH  `FLEET_PHASE_DISPATCH_ENABLE` is not
                                        `true`: a whole-ticket run has no
                                        fleetd boundary to record at
    CONTROL_FACTS_PIPELINE_TOO_OLD      the installed ticket-auto-pipeline is
                                        below the flag's own minimum, cannot
                                        be found or read, or
                                        `requires-flags.tsv` is missing,
                                        unreadable or has no line for the
                                        flag ("no minimum")
    CONTROL_FACTS_ROOT_STALE            `FLEET_SCRIPT_ROOT` is set and the
                                        root lacks `lib/control-facts.sh`
                                        or `lib/directive-fetch.sh`, or
                                        its `pipeline-version` is missing or
                                        below the flag's own minimum
    CONTROL_FACTS_START_NOT_SEEN        fleetd's own command line does not
                                        hold `fleetd/__main__.py`
                                        (`python -m`, a relative path): the
                                        live-fleetd checks of approve.sh,
                                        reject.sh and
                                        fleet-directive-confirm.sh look for
                                        that text and would not see this
                                        fleetd. Checked by fleetd's own
                                        start only, never by the env check
                                        (another process)

The pipeline ships `lib/control-facts.sh` from 0.206.0 (slice 3). A script
root built from an older pipeline lacks it, so the flag cannot be turned on
together with such a root. `lib/directive-fetch.sh` (slice 6a) is the
same. Neither file is on `script_root_files.txt`: they are checked here,
with the flag on only, so an older root still starts with the flag off.

**It is not a security boundary.** fleetd and its workers are one Linux
user. These checks stop a configuration that would record nothing, or whose
scripts would never read what is recorded, from starting silently.

Stdlib only; runs as a script too, for the env check:

    python3 control_facts_flag.py refusals   one line per refusal,
                                             `<code><TAB><setting><TAB><msg>`;
                                             exit 0 none, 1 any
    python3 control_facts_flag.py home-lib   `<state><TAB><detail>`; exit 0
"""

import json
import os
import re
import sys
from pathlib import Path

try:
    from fleetd import helper as _helper
    from fleetd import plugin_root as _plugin_root
except ImportError:  # run beside helper.py as a script (the env check)
    _own = os.path.dirname(os.path.realpath(__file__))
    if _own not in sys.path:  # `PYTHONSAFEPATH` leaves a script's folder out
        sys.path.insert(0, _own)
    import helper as _helper
    import plugin_root as _plugin_root

FLAG = 'FLEET_CONTROL_FACTS'
PHASE_DISPATCH = 'FLEET_PHASE_DISPATCH_ENABLE'
PIPELINE = 'ticket-auto-pipeline'
REQUIRES_FLAGS = Path(__file__).resolve().parent.parent / 'requires-flags.tsv'
# The pipeline file the flag's consumers source (from slice 3). Workers run
# the home copy when FLEET_SCRIPT_ROOT is unset.
FACTS_LIB = 'lib/control-facts.sh'
VERSION_FILE = 'pipeline-version'  # written by the script-root build
HOME_LIB = Path('.claude') / 'skills' / 'lib' / 'control-facts.sh'
# Every pipeline file the flag needs in a script root, checked here with
# the flag on only and kept off script_root_files.txt (an older root still
# starts with the flag off, F15): the facts lib, and fleetd's own directive
# fetch (slice 6a, `directive-fetch` helper row).
DIRECTIVE_FETCH = 'lib/directive-fetch.sh'
ROOT_FILES = (FACTS_LIB, DIRECTIVE_FETCH)

NEEDS_PHASE_DISPATCH = 'CONTROL_FACTS_NEEDS_PHASE_DISPATCH'
PIPELINE_TOO_OLD = 'CONTROL_FACTS_PIPELINE_TOO_OLD'
ROOT_STALE = 'CONTROL_FACTS_ROOT_STALE'
START_NOT_SEEN = 'CONTROL_FACTS_START_NOT_SEEN'
# The text `control_facts_switch_live` (the pipeline's lib/control-facts.sh)
# and `terminal_decision.switch_live` look for in a live fleetd's command
# line; `bin/fleetd-start.sh` starts fleetd with it.
START_MARK = 'fleetd/__main__.py'
HOME_LIB_CODE = 'CONTROL_FACTS_HOME_LIB'

# home_lib_state answers.
HOME_OK = 'ok'                  # the home copy equals the pipeline's
HOME_MISSING = 'missing'        # the pipeline has it, the home copy not
HOME_DIFFERENT = 'different'    # both exist, other bytes
HOME_NOT_SHIPPED = 'not-shipped'  # the pipeline has no such file yet
HOME_UNKNOWN = 'unknown'        # no pipeline folder found
HOME_OFF = 'off'                # the flag is off: nothing compared

_VERSION = re.compile(r'([0-9]{1,9})\.([0-9]{1,9})\.([0-9]{1,9})')
_READ_LIMIT = 1024 * 1024
COMMENT = chr(35)  # a line that starts with it is a comment


def _env(environ):
    return os.environ if environ is None else environ


def enabled(environ=None):
    """True only for the exact value `true`. Unset, empty and any other
    value are off, as `features.json` says."""
    if environ is None:
        return os.environ.get('FLEET_CONTROL_FACTS', 'false') == 'true'
    return environ.get(FLAG, 'false') == 'true'


def version_numbers(text):
    match = _VERSION.fullmatch(str(text).strip())
    return tuple(int(part) for part in match.groups()) if match else None


def flag_minimum(path=None, flag=FLAG, plugin=PIPELINE):
    """(minimum as text, None) for the flag's line in `requires-flags.tsv`,
    or (None, why) when the file is missing, cannot be read, has no line
    for the flag and plugin, or its last such line does not hold three
    numbers. A line that starts with `#` is a comment."""
    target = Path(path or REQUIRES_FLAGS)
    try:
        if target.is_symlink() or not target.is_file():
            return None, f'{target.name} is missing'
        lines = target.read_text().splitlines()
    except (OSError, ValueError):
        return None, f'{target.name} cannot be read'
    found = None
    for line in lines:
        if line.lstrip().startswith(COMMENT):
            continue
        parts = [part.strip() for part in line.rstrip('\r').split('\t')]
        if len(parts) >= 3 and parts[0] == flag and parts[1] == plugin:
            found = parts[2]
    if found is None:
        return None, f'{target.name} has no line for {flag} and {plugin}'
    if version_numbers(found) is None:
        return None, (f'{target.name}: the minimum for {flag} is not three '
                      f'numbers')
    return found, None


def installed_root(plugin=PIPELINE):
    """The folder of the installed plugin (the one resolver), or None."""
    try:
        root = _plugin_root.plugin_root(plugin)
    except Exception:  # noqa: BLE001 - an unreadable record is "none"
        return None
    return Path(root) if root else None


def installed_version(plugin=PIPELINE):
    """The installed plugin's version from its `plugin.json`, or None."""
    root = installed_root(plugin)
    if root is None:
        return None
    try:
        data = json.loads((root / '.claude-plugin' / 'plugin.json')
                          .read_text())
    except (OSError, ValueError):
        return None
    version = data.get('version') if isinstance(data, dict) else None
    return version if isinstance(version, str) and version else None


def is_plain_file(path):
    try:
        return path.is_file() and not path.is_symlink()
    except OSError:
        return False


def _root_problem(root, minimum):
    """Why the script root is stale for the flag, or None."""
    if not is_plain_file(root / FACTS_LIB):
        return (f'the folder lacks {FACTS_LIB}, which the flag\'s scripts '
                f'source; old scripts in it would never read the facts')
    if not is_plain_file(root / DIRECTIVE_FETCH):
        return (f'the folder lacks {DIRECTIVE_FETCH}, which fleetd runs to '
                f'fetch an epic\'s Branch Directive')
    if minimum is None:
        return 'the flag has no minimum, so the age of the folder cannot be told'
    marker = root / VERSION_FILE
    try:
        if not is_plain_file(marker):
            raise OSError
        text = marker.read_text().strip()
    except (OSError, ValueError):
        return f'the folder has no {VERSION_FILE}, so its age cannot be told'
    have = version_numbers(text)
    if have is None:
        return f'{VERSION_FILE} does not hold a version'
    if have < version_numbers(minimum):
        return (f'the folder was built from {PIPELINE} {text}; the flag '
                f'needs {minimum} or later (requires-flags.tsv)')
    return None


def own_command(pid='self'):
    """The command line of this process as the live-fleetd checks read a
    fleetd's (`/proc/<pid>/cmdline`, each NUL a space), '' when it cannot
    be read (they could not read it either)."""
    try:
        with open(f'/proc/{pid}/cmdline', 'rb') as handle:
            raw = handle.read(_READ_LIMIT)
    except OSError:
        return ''
    return raw.replace(b'\0', b' ').decode('utf-8', 'replace')


def refusals(environ=None, requires_path=None, installed=None,
             command=None):
    """[(code, setting, message)] for a start with the flag on; [] with the
    flag off or nothing wrong. A message names settings and files, never a
    setting's value. `installed` replaces `installed_version` (tests).
    `command`: fleetd's own command line, or a function that gives it
    (asked with the flag on only); None (the env check, which is another
    process) checks none. Never raises: a check that cannot run is a
    refusal."""
    env = _env(environ)
    if not enabled(env):
        return []
    found = []
    try:
        if command is not None:
            line = command() if callable(command) else command
            if not isinstance(line, str) or START_MARK not in line:
                found.append((START_NOT_SEEN, FLAG,
                              f'{FLAG}=true and fleetd\'s command line does '
                              f'not hold {START_MARK}: approve.sh, reject.sh '
                              f'and fleet-directive-confirm.sh would not see '
                              f'this fleetd. Start it with fleet-controller/'
                              f'bin/fleetd-start.sh, or as python3 '
                              f'<folder>/{START_MARK}'))
        if env.get(PHASE_DISPATCH, 'false') != 'true':
            found.append((NEEDS_PHASE_DISPATCH, FLAG,
                          f'{FLAG}=true needs {PHASE_DISPATCH}=true: a '
                          f'whole-ticket run has no fleetd boundary at '
                          f'which facts are recorded'))
        minimum, why = flag_minimum(requires_path)
        have = installed() if installed is not None else installed_version()
        if minimum is None:
            found.append((PIPELINE_TOO_OLD, FLAG,
                          f'{FLAG}=true and the flag has no minimum: {why}'))
        elif have is None or version_numbers(have) is None:
            found.append((PIPELINE_TOO_OLD, FLAG,
                          f'{FLAG}=true and {PIPELINE} is not installed or '
                          f'its version cannot be read; the flag needs '
                          f'{minimum} or later'))
        elif version_numbers(have) < version_numbers(minimum):
            found.append((PIPELINE_TOO_OLD, FLAG,
                          f'{FLAG}=true and {PIPELINE} is {have}; the flag '
                          f'needs {minimum} or later (requires-flags.tsv)'))
        root = _helper.configured_root(env)
        if root is not None:
            problem = _root_problem(Path(root), minimum)
            if problem is not None:
                found.append((ROOT_STALE, _helper.SCRIPT_ROOT_SETTING,
                              f'{FLAG}=true and {_helper.SCRIPT_ROOT_SETTING}'
                              f' is set: {problem}. Rebuild the folder with '
                              f'fleet-controller/bin/'
                              f'fleet-script-root-build.sh'))
    except Exception as exc:  # noqa: BLE001 - an unchecked start is refused
        found.append((PIPELINE_TOO_OLD, FLAG,
                      f'{FLAG}=true and the check could not run '
                      f'({type(exc).__name__})'))
    return found


def _bytes(path):
    """The file's bytes, None when absent; raises OSError when it exists
    and cannot be read as a regular file within the limit."""
    if not os.path.lexists(path):
        return None
    if path.is_symlink() or not path.is_file():
        raise OSError('not a regular file')
    with open(path, 'rb') as handle:
        data = handle.read(_READ_LIMIT + 1)
    if len(data) > _READ_LIMIT:
        raise OSError('too large')
    return data


def home_lib_state(environ=None, home=None, pipeline=None):
    """(state, detail) for the home copy of `lib/control-facts.sh` against
    the installed pipeline's (`pipeline` replaces that folder). With the
    flag off: (`off`, ''), and nothing is read. Never raises."""
    env = _env(environ)
    if not enabled(env):
        return HOME_OFF, ''
    try:
        source_root = Path(pipeline) if pipeline else installed_root()
        if source_root is None:
            return HOME_UNKNOWN, f'{PIPELINE} folder not found'
        try:
            source = _bytes(source_root / FACTS_LIB)
        except OSError:
            return HOME_UNKNOWN, f'{FACTS_LIB} of {PIPELINE} cannot be read'
        if source is None:
            return HOME_NOT_SHIPPED, (f'{PIPELINE} has no {FACTS_LIB} yet; '
                                      f'nothing to compare')
        base = Path(home) if home else Path(env.get('HOME') or Path.home())
        try:
            copy = _bytes(base / HOME_LIB)
        except OSError:
            return HOME_DIFFERENT, ('~/.claude/skills/lib/control-facts.sh '
                                    'is not a readable regular file')
        if copy is None:
            return HOME_MISSING, ('~/.claude/skills/lib/control-facts.sh is '
                                  'missing; workers run the home copy, and '
                                  'the shared-scripts check adds it at its '
                                  'next entry point')
        if copy != source:
            return HOME_DIFFERENT, ('~/.claude/skills/lib/control-facts.sh '
                                    f'differs from {PIPELINE}\'s; the '
                                    'shared-scripts check replaces it at '
                                    'its next entry point')
        return HOME_OK, ''
    except Exception as exc:  # noqa: BLE001 - a health row, never a crash
        return HOME_UNKNOWN, f'the check could not run ({type(exc).__name__})'


# ── Where a person's approve.sh finds the ledger (slice 3, design D5) ──────

LEDGER_PATH_CODE = 'CONTROL_FACTS_LEDGER_PATH'
_STATE_NAMES = ('FLEET_STATE_DIR', 'FLEETD_WORKSPACE')


def person_state_dir(environ=None, repos_root=None):
    """fleetd's state directory as a person's shell finds it, or None.

    `FLEET_CONTROL_STATE_DIR` when absolute (a relative value: None, fleetd
    refuses to start on it), else `FLEET_STATE_DIR`, else
    `FLEETD_WORKSPACE`, else `repos_root`: what fleetd's own
    `_resolve_state_dir` gives when fleetd runs from `repos_root`. The bash
    twin is `control_facts_control_root` in the pipeline's
    lib/control-facts.sh."""
    env = _env(environ)
    control = env.get('FLEET_CONTROL_STATE_DIR') or ''
    if control:
        if not control.startswith('/'):
            return None
        return Path(control.rstrip('/') or '/')
    for name in _STATE_NAMES:
        if env.get(name):
            return Path(env[name])
    return Path(repos_root) if repos_root else None


def ledger_path_state(environ=None, repos_root=None, cwd=None):
    """(state, detail) for the env check, run in fleetd's environment.

    `ok`: a person's shell that holds only `REPOS_ROOT` finds the same
    control directory as this environment. `warn`: it would find another
    one, so approve.sh would see no `control-facts.on` and record no
    decision; the detail names the setting to export. `unknown`: no
    directory can be worked out here."""
    env = _env(environ)
    repos = repos_root if repos_root is not None else env.get('REPOS_ROOT')
    here = person_state_dir(env, cwd or os.getcwd())
    plain = person_state_dir({}, repos) if repos else None
    if here is None:
        return 'unknown', 'the control directory cannot be worked out here'
    if plain is not None and os.path.abspath(str(here)) == os.path.abspath(
            str(plain)):
        return 'ok', (f'a person\'s approve.sh finds the control directory '
                      f'from REPOS_ROOT ({here})')
    names = [n for n in ('FLEET_CONTROL_STATE_DIR',) + _STATE_NAMES
             if env.get(n)]
    setting = names[0] if names else 'FLEET_STATE_DIR'
    return 'warn', (f'fleetd\'s control directory is {here}; a person\'s '
                    f'shell finds it only with {setting}={here} exported '
                    f'(else approve.sh records no ledger decision and the '
                    f'running-worker check does not run)')


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    if args == ['refusals']:
        found = refusals()
        for code, setting, message in found:
            print(f'{code}\t{setting}\t{message}')
        return 1 if found else 0
    if args == ['home-lib']:
        state, detail = home_lib_state()
        print(f'{state}\t{detail}')
        return 0
    if args == ['ledger-path']:
        state, detail = ledger_path_state()
        print(f'{state}\t{detail}')
        return 0
    print('usage: control_facts_flag.py refusals|home-lib|ledger-path',
          file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main())
