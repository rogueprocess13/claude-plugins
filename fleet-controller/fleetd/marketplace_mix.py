"""
fleetd notices that the pipeline it uses comes from another marketplace
than fleet-controller (plugin-repo-split, design D14).

Two marketplaces ship a plugin named `ticket-auto-pipeline`: the private one
with all four plugins, and the public one with the pipeline alone. The rule
for a host that runs fleet-controller: install all four plugins from one
marketplace. A host that breaks the rule has two copies writing one
`~/.claude/skills`, and its isolated workers enable the pipeline under a
marketplace name that has none (`FLEET_WORKER_PLUGIN_MARKETPLACE`).

A warning, never a refusal: fleetd starts and works as before.

Rules
  - Only a fleetd whose own folder is under ~/.claude/plugins/cache looks.
    A source checkout never warns.
  - The pipeline folder is the one the resolver names (`plugin_root.py`).
    No folder, or a folder outside the plugin cache (a development root),
    is no warning.
  - A marketplace is the folder name under the cache:
    ~/.claude/plugins/cache/<marketplace>/<plugin>/<version>. A name with
    other characters than letters, digits, `.`, `_` and `-` is "not known"
    and no warning.
  - The pipeline's marketplace is compared with fleet-controller's own
    (`why: fleet`). When they are equal and workers run isolated, it is
    compared with the name workers enable their plugins under
    (`why: workers`).

File in the control directory
  fleetd-marketplace.json  {pid, pipeline, expected, why, noticed, at}
                           while the two differ. The dashboard reads it.
                           Removed by a start that finds them equal.

Stdlib only. Nothing here raises into the caller.
"""

import io
import json
import os
import re
from datetime import datetime, timezone

from fleetd import control_state, worker_file

try:
    from fleetd import plugin_root as _plugin_root_mod
except Exception:  # noqa: BLE001 - the check degrades to "no warning"
    _plugin_root_mod = None

PIPELINE = 'ticket-auto-pipeline'
KIND = 'marketplace-mix'
#: More bytes than this is not the state file.
_LIMIT = 4096
_NAME = re.compile(r'[A-Za-z0-9._-]{1,100}')

_OWN_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def marketplace_of(folder, home=None):
    """The marketplace an installed plugin folder belongs to, or None: the
    folder is not under <home>/.claude/plugins/cache/<marketplace>/<plugin>,
    or the name has a character that is not allowed."""
    home = os.environ.get('HOME', '') if home is None else str(home)
    folder = str(folder or '').rstrip('/')
    if not home or not folder:
        return None
    cache = os.path.join(home, '.claude', 'plugins', 'cache').rstrip('/')
    for path, top in ((folder, cache),
                      (os.path.realpath(folder), os.path.realpath(cache))):
        if not (path + '/').startswith(top + '/'):
            continue
        parts = [p for p in path[len(top):].split('/') if p]
        if len(parts) < 2 or not _NAME.fullmatch(parts[0]):
            return None
        return parts[0]
    return None


def _resolve(home):
    if _plugin_root_mod is None:
        return None
    # The resolver's own lines (a refused file) are not this check's.
    return _plugin_root_mod.plugin_root(PIPELINE, home=home,
                                        stderr=io.StringIO())


def find(own_root=None, home=None, resolve=None, isolated=False,
         worker_marketplace=''):
    """None, or {'pipeline', 'expected', 'why'} when the pipeline's
    marketplace is not the expected one. `resolve` gives the pipeline's
    folder (default: the resolver). Never raises."""
    try:
        own_root = _OWN_ROOT if own_root is None else str(own_root)
        home = os.environ.get('HOME', '') if home is None else str(home)
        own = marketplace_of(own_root, home)
        if own is None:
            return None          # a checkout, or a layout that is not known
        folder = resolve() if resolve is not None else _resolve(home)
        if not folder:
            return None          # no pipeline: PLUGIN_REQUIRES says so
        pipeline = marketplace_of(folder, home)
        if pipeline is None:
            return None          # a development root
        if pipeline != own:
            return {'pipeline': pipeline, 'expected': own, 'why': 'fleet'}
        workers = str(worker_marketplace or '')
        if isolated and workers and pipeline != workers \
                and _NAME.fullmatch(workers):
            return {'pipeline': pipeline, 'expected': workers,
                    'why': 'workers'}
        return None
    except Exception:  # noqa: BLE001 - never into fleetd's start
        return None


def text(found):
    """One sentence for the log, the notice and the dashboard."""
    if found['why'] == 'workers':
        return (f"ticket-auto-pipeline is installed from marketplace "
                f"{found['pipeline']}, but workers enable it from "
                f"{found['expected']} (FLEET_WORKER_PLUGIN_MARKETPLACE): a "
                f"worker gets no pipeline. Set "
                f"FLEET_WORKER_PLUGIN_MARKETPLACE={found['pipeline']}")
    return (f"ticket-auto-pipeline is installed from marketplace "
            f"{found['pipeline']}, fleet-controller from "
            f"{found['expected']}. Install all four plugins from one "
            f"marketplace and remove the other copy of the pipeline")


def _path(state_dir):
    return control_state.path(KIND, str(state_dir))


def noticed(state_dir, found):
    """True when a notice was already sent for this pair, also by an
    earlier fleetd."""
    try:
        got = worker_file.read_json_path(_path(state_dir), limit=_LIMIT)
    except (OSError, ValueError):
        return False
    if not got.ok:
        return False
    return (got.data.get('noticed') is True
            and all(got.data.get(k) == found[k]
                    for k in ('pipeline', 'expected', 'why')))


def write_state(state_dir, found, was_noticed, pid=None):
    """True when the state file was written."""
    payload = dict(found)
    payload.update({
        'pid': os.getpid() if pid is None else pid,
        'noticed': bool(was_noticed),
        'at': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    })
    try:
        worker_file.write_atomic_path(
            _path(state_dir), json.dumps(payload) + '\n', mode=0o644)
        return True
    except Exception:  # noqa: BLE001 - the warning is still logged
        return False


def clear(state_dir):
    try:
        worker_file.remove_path(_path(state_dir))
    except Exception:  # noqa: BLE001 - nothing to remove, or not ours
        pass
