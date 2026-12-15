"""Why the pipeline control runs cannot serve two Linux users, or None.

In a two-user deployment every control-run script reads and writes a
worker's files through `lib/worker-zone.sh` of the pipeline it was started
from. A pipeline that does not have the file, or has it from a version whose
scripts still read by path, would let a worker's planted link or FIFO reach
control. So fleetd does not start on one (two-user-split P3c), whichever
place the scripts come from:

    `FLEET_SCRIPT_ROOT` set    the root's `lib/worker-zone.sh` and its
                               `pipeline-version`
    unset                      `worker-zone.sh` in the folder fleetd takes
                               the scripts from, and the installed version

The minimum is the `two-user-deployment` line of `requires-flags.tsv`. The
file is not on `script_root_files.txt`: a root built from an older pipeline
still starts with one user, where nothing here is asked or read.

Stdlib only. Nothing here raises.
"""

from pathlib import Path

from fleetd import control_facts_flag as _flag
from fleetd import helper as _helper

CODE = 'TWO_USER_PIPELINE_TOO_OLD'
SETTING = 'two-user-deployment'  # the line's name, no environment setting
LIBRARY = 'worker-zone.sh'
# The newest function the scripts call. A home copy can be older than the
# installed version says, after a half sync.
NEEDED = '\nwz_view() {'


def _why(environ, requires_path, installed):
    minimum, why = _flag.flag_minimum(requires_path, flag=SETTING)
    if minimum is None:
        return f'the minimum is not known: {why}'
    root = _helper.configured_root(environ)
    lib = _helper.script_lib_dir(environ)
    place = (f'{_helper.SCRIPT_ROOT_SETTING} names a folder'
             if root is not None else "the folder of the pipeline's scripts is one")
    if not _flag.is_plain_file(lib / LIBRARY):
        return f'{place} with no lib/{LIBRARY}'
    if NEEDED not in (lib / LIBRARY).read_text():
        return f'{place} with an older lib/{LIBRARY}'
    if root is not None:
        try:
            have = (root / _flag.VERSION_FILE).read_text().strip()
        except (OSError, ValueError):
            have = None
    else:
        have = (installed or _flag.installed_version)()
    if have is None or _flag.version_numbers(have) is None:
        return f'its {_flag.PIPELINE} version cannot be read'
    if _flag.version_numbers(have) < _flag.version_numbers(minimum):
        return f'{_flag.PIPELINE} there is {have}'
    return None


def refusal(environ=None, requires_path=None, installed=None):
    """The stderr text of a refused start, or None. None at once with one
    Linux user. `installed` replaces `installed_version` (tests)."""
    if not _helper.two_user():
        return None
    try:
        why = _why(environ, requires_path, installed)
    except Exception as exc:  # noqa: BLE001 - an unchecked start is refused
        why = f'the check could not run ({type(exc).__name__})'
    if why is None:
        return None
    return (f'{CODE}: this is a two-user deployment and {why}; the scripts '
            f"must read a worker's files through lib/{LIBRARY} "
            f'(the {SETTING} line of requires-flags.tsv). Update the '
            f'pipeline, and rebuild the script root with '
            f'fleet-controller/bin/fleet-script-root-build.sh')
