"""
The one answer to "which folder holds plugin <name>?" for fleetd
(installed-root-resolution, PR B).

The Python side of `lib/plugin-root.sh` (the same file byte for byte in
ticket-auto-pipeline, fleet-controller and ticket-planner). Both follow one
order and `tests/test_plugin_root_parity.py` runs them on the same fixtures.

Order
  1. own tree    this module is NOT under ~/.claude/plugins/cache, and its own
                 plugin folder, or a folder named <plugin> beside that one,
                 holds .claude-plugin/plugin.json with "name": "<plugin>".
                 A checkout, CI and a test run their own code, also on a host
                 that has the plugin installed.
  2. dev root    the root recorded in ~/.claude/skills/lib/.plugin-root, when
                 it is outside the plugin cache: that folder, or the folder
                 named <plugin> beside it. For ticket-planner the pointer
                 ~/.claude/skills/lib/.ticket-planner-dev-root is read first.
  3. the record  ~/.claude/plugins/installed_plugins.json: the entry with the
                 newest `lastUpdated` under a key `<plugin>@<marketplace>`.
                 Its folder must exist, hold .claude-plugin/plugin.json and be
                 under ~/.claude/plugins. An entry with a `projectPath` counts
                 only when the current directory is inside that project. A
                 file that does not parse is read again (3 reads, about
                 300 ms), then counts as no record. A top-level `version`
                 other than 2 is one stderr line and no root.
  4. nothing     None. Never a cache folder the record does not list, and
                 never an older entry when the newest one's folder is gone.

Test seams, both ignored in a fleet worker (FLEET_WORKER_PID or
FLEET_GENERATION set): PLUGIN_ROOT_SELF (this module's own plugin folder) and
PLUGIN_ROOT_FILE (the .plugin-root file to read).

Stdlib only. CLI: `python3 plugin_root.py <plugin>`; exit 0 found, 1 not
found, 2 usage.
"""

import json
import os
import re
import sys
import time

_OWN_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
_PLUGIN_NAME_RE = re.compile(r'^[a-z0-9-]+$')
_READ_TRIES = 3
_READ_PAUSE_SECS = 0.15


def _worker(env):
    return bool(env.get('FLEET_WORKER_PID') or env.get('FLEET_GENERATION'))


def _strip(path):
    """Without trailing slashes; '/' stays '/'."""
    path = str(path)
    stripped = path.rstrip('/')
    return stripped if stripped or not path else '/'


def _real(path):
    """Resolved real directory, or the text itself when it does not resolve."""
    try:
        if os.path.isdir(path):
            return os.path.realpath(path)
    except OSError:
        pass
    return _strip(path)


def _under(path, parent):
    """True when folder `path` is `parent` or inside it, by text or resolved."""
    path, parent = _strip(path), _strip(parent)
    if not path or not parent:
        return False
    if (path + '/').startswith(parent + '/'):
        return True
    return (_real(path) + '/').startswith(_real(parent) + '/')


def _name_is(folder, plugin):
    """True when `folder` holds .claude-plugin/plugin.json naming `plugin`."""
    manifest = os.path.join(_strip(folder), '.claude-plugin', 'plugin.json')
    try:
        with open(manifest, encoding='utf-8') as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return False
    return isinstance(data, dict) and data.get('name') == plugin


def _tree(folder, plugin):
    """`folder`, or the folder named `plugin` beside it, when its plugin.json
    names `plugin`; else None."""
    folder = _strip(folder)
    if not folder:
        return None
    if _name_is(folder, plugin):
        return folder
    if '/' not in folder:
        return None
    sibling = folder.rsplit('/', 1)[0] + '/' + plugin
    if _name_is(sibling, plugin):
        return sibling
    return None


def _marker(path):
    """First line of a plain file (not a symlink) holding an absolute path."""
    if not path:
        return None
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            return None
        with open(path, encoding='utf-8', errors='replace') as fh:
            line = fh.readline()
    except OSError:
        return None
    line = line.rstrip('\n').rstrip('\r')
    if not line.startswith('/'):
        return None
    return _strip(line)


def _sort_key(value):
    """jq's `.lastUpdated // "" | tostring`."""
    if value is None or value is False:
        return ''
    if isinstance(value, str):
        return value
    return json.dumps(value)


def _in_project(project, cwd, cwd_real):
    project = _strip(project)
    return ((cwd + '/').startswith(project + '/')
            or (cwd_real + '/').startswith(project + '/'))


def records(home=None, cwd=None, sleep=time.sleep, stderr=None):
    """{plugin: (version, installPath)} for every plugin with a record: the
    entry with the newest `lastUpdated`, the folder not checked. None when
    there is no readable record (no file, not parseable after three reads, or
    a `version` other than 2, which also writes one line to stderr)."""
    home = home if home is not None else os.environ.get('HOME', '')
    if not home:
        return None
    path = os.path.join(home, '.claude', 'plugins', 'installed_plugins.json')
    if not os.path.isfile(path):
        return None
    if cwd is None:
        cwd = os.environ.get('PWD') or os.getcwd()
    try:
        cwd_real = os.path.realpath(cwd)
    except OSError:
        cwd_real = cwd
    data = None
    for attempt in range(_READ_TRIES):
        try:
            with open(path, encoding='utf-8') as fh:
                data = json.load(fh)
            if not isinstance(data, dict):
                raise ValueError('not an object')
            plugins = data.get('plugins')
            if plugins is None:
                plugins = {}
            if not isinstance(plugins, dict):
                raise ValueError('plugins is not an object')
            break
        except (OSError, ValueError):
            data = None
            if attempt + 1 < _READ_TRIES:
                sleep(_READ_PAUSE_SECS)
    if data is None:
        return None
    if 'version' in data:
        version = data['version']
        text = version if isinstance(version, str) else json.dumps(version)
        if text != '2':
            print(f'plugin-root: {path} has version {text}, expected 2; '
                  'no plugin folder resolved from it',
                  file=stderr if stderr is not None else sys.stderr)
            return None

    grouped = {}
    for key in sorted(plugins):
        entries = plugins[key]
        if '@' not in key or not isinstance(entries, list):
            continue
        usable = grouped.setdefault(key.split('@')[0], [])
        for entry in entries:
            if not isinstance(entry, dict):
                continue
            install = entry.get('installPath')
            if not isinstance(install, str) or not install:
                continue
            project = entry.get('projectPath')
            if project is None or project is False:
                project = ''
            if not isinstance(project, str):
                continue
            if project and not _in_project(project, cwd, cwd_real):
                continue
            usable.append(entry)
    out = {}
    for plugin, usable in grouped.items():
        if not usable:
            continue
        # A stable sort, then the last: on a tie the entry listed last wins.
        newest = sorted(usable, key=lambda e: _sort_key(e.get('lastUpdated')))[-1]
        install = _strip(newest['installPath'])
        version = newest.get('version')
        if version is None or version is False:
            version = ''
        elif not isinstance(version, str):
            version = json.dumps(version)
        out[plugin] = (version or install.rsplit('/', 1)[-1], install)
    return out


def plugin_root(plugin, marker=None, home=None, cwd=None, env=None,
                sleep=time.sleep, stderr=None):
    """The folder of `plugin` as a string, or None.

    `marker` is the recorded-root file read in step 2 (default
    <home>/.claude/skills/lib/.plugin-root).
    """
    env = os.environ if env is None else env
    home = home if home is not None else env.get('HOME', '')
    if not isinstance(plugin, str) or not _PLUGIN_NAME_RE.match(plugin):
        return None
    cache = os.path.join(home, '.claude', 'plugins', 'cache') if home else ''
    worker = _worker(env)

    # 1. own tree
    own = _OWN_ROOT
    if env.get('PLUGIN_ROOT_SELF') and not worker:
        own = _strip(env['PLUGIN_ROOT_SELF'])
    if own and (not home or not _under(own, cache)):
        found = _tree(own, plugin)
        if found:
            return found

    # 2. persisted development root
    if home:
        skills_lib = os.path.join(home, '.claude', 'skills', 'lib')
        if plugin == 'ticket-planner':
            dev = _marker(os.path.join(skills_lib, '.ticket-planner-dev-root'))
            if dev and os.path.isdir(dev) and not _under(dev, cache):
                found = _tree(dev, plugin)
                if found:
                    return found
                if _name_is(dev + '/' + plugin, plugin):
                    return dev + '/' + plugin
        if env.get('PLUGIN_ROOT_FILE') and not worker:
            marker = env['PLUGIN_ROOT_FILE']
        elif not marker:
            marker = os.path.join(skills_lib, '.plugin-root')
        dev = _marker(str(marker))
        if dev and os.path.isdir(dev) and not _under(dev, cache):
            found = _tree(dev, plugin)
            if found:
                return found

    # 3. the install record
    recs = records(home=home, cwd=cwd, sleep=sleep, stderr=stderr)
    if not recs or plugin not in recs:
        return None
    path = recs[plugin][1]
    if not os.path.isdir(path):
        return None
    if not os.path.isfile(os.path.join(path, '.claude-plugin', 'plugin.json')):
        return None
    if not _under(path, os.path.join(home, '.claude', 'plugins')):
        return None
    return path


def plugin_file(plugin, rel, **kwargs):
    """<folder>/<rel> when that file exists, else None."""
    rel = str(rel).lstrip('/')
    if not rel:
        return None
    root = plugin_root(plugin, **kwargs)
    if root is None:
        return None
    path = root + '/' + rel
    return path if os.path.isfile(path) else None


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) == 2 and argv[0] == 'root':
        argv = argv[1:]
    if len(argv) != 1 or not _PLUGIN_NAME_RE.match(argv[0]):
        print('usage: plugin_root.py <plugin>', file=sys.stderr)
        return 2
    root = plugin_root(argv[0])
    if root is None:
        return 1
    print(root)
    return 0


if __name__ == '__main__':
    sys.exit(main())
