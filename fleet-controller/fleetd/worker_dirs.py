"""The folders control and the workers share in a two-user deployment
(two-user-split, slice P4): the exchange root, a ticket's exchange folder
and the scratch directory.

**With no deployment file nothing here does anything.** `use_deployment`
returns at once, no folder is made or looked at, and the environment is not
touched.

With a deployment file that says two users (`assurance.Deployment`):

    folder                         owner    group          mode  made by
    exchange root                  control  workspace_gid  0711  the image
    <exchange root>/<ticket>       control  workspace_gid  3770  fleetd
    scratch directory              control  workspace_gid  3770  fleetd

- `control_uid` and `workspace_gid` come from the deployment file and from
  nowhere else. A file with no `workspace_gid` names no group: nothing is
  made and the self-check item `worker-dirs` fails.
- The scratch directory is the one folder `TICKET_TMP_DIR` names in
  fleetd's own environment (an absolute path with no `.` or `..`). fleetd
  makes it at start and looks at it again at every self-check. Every folder
  above it must belong to root or control and must not be writable by its
  group or by others, so a worker can neither replace the folder nor plant
  one before fleetd makes it. A folder control already owns gets the group
  and the mode again when they differ; a folder of another owner is refused
  and never changed.
- `use_deployment` sets `TICKET_TMP_OWNER_UID` (control) and
  `TICKET_TMP_GROUP_GID` (the workspace group) in fleetd's own environment,
  over any value that was there. Every process fleetd starts gets its
  environment from fleetd's, so workers, helpers and
  `phase_dispatch.ticket_tmp_dir` all apply the same named-owner rule
  (`ticket-auto-pipeline/lib/ticket-tmp.sh`) to the same folder. Bash never
  reads the deployment file. A deployment file that cannot be trusted, or
  one with no `workspace_gid`, removes both names: a value an operator left
  in the environment is not a value of the deployment file.
- The exchange root is never made or changed here: it is a mount point the
  image prepares. Its ticket folders are made by `fleetd/exchange.py`.

`problem` is what the self-check item `worker-dirs` reports: '' or one
fixed code. Codes name a rule, never a path or a value.

This is structure, not a security boundary, until the split is on and the
self-check passes on the built image. Both users are still in one group:
one worker can write another ticket's files in both folders.

Stdlib only. Nothing here raises into the caller.
"""

import os

try:
    from fleetd import control_state
    from fleetd import worker_file
except ImportError:  # run from inside the folder
    import control_state
    import worker_file

SCRATCH_SETTING = 'TICKET_TMP_DIR'
OWNER_SETTING = 'TICKET_TMP_OWNER_UID'
GROUP_SETTING = 'TICKET_TMP_GROUP_GID'
#: The mode of the scratch directory and of a ticket's exchange folder.
SHARED_MODE = 0o3770
#: The mode of the exchange root.
EXCHANGE_ROOT_MODE = 0o711

#: The folder above which nothing is judged. `/` everywhere but in a test,
#: which builds its folders under a scratch folder of its own.
TOP = '/'

_DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
_UNSET = object()
# What `use_deployment` replaced in the environment, for `reset_for_test`.
_saved = None


def ids(deployment):
    """(control uid, workspace gid) of a trusted two-user deployment file
    that names both, else None."""
    if not deployment.two_user:
        return None
    data = deployment.data or {}
    control, group = data.get('control_uid'), data.get('workspace_gid')
    if not isinstance(control, int) or not isinstance(group, int):
        return None
    if isinstance(control, bool) or isinstance(group, bool):
        return None
    return control, group


def use_deployment(deployment, environ=None):
    """Take the deployment file's answer. No file, or one user: nothing.
    Two users: the named owner and group of the scratch directory are set
    in `environ` (fleetd's own environment by default) from the file, or
    removed when the file does not give them. Returns whether they are
    set."""
    global _saved
    if not deployment.two_user:
        return False
    env = os.environ if environ is None else environ
    if environ is None and _saved is None:
        _saved = {name: env.get(name, _UNSET)
                  for name in (OWNER_SETTING, GROUP_SETTING)}
    named = ids(deployment)
    if named is None:
        env.pop(OWNER_SETTING, None)
        env.pop(GROUP_SETTING, None)
        return False
    env[OWNER_SETTING] = str(named[0])
    env[GROUP_SETTING] = str(named[1])
    return True


def reset_for_test():
    """Put back what `use_deployment` replaced in fleetd's environment."""
    global _saved
    saved, _saved = _saved, None
    for name, value in (saved or {}).items():
        if value is _UNSET:
            os.environ.pop(name, None)
        else:
            os.environ[name] = value


def _code(prefix, reason):
    return f'{prefix}_{str(reason).upper().replace("-", "_")}'


def _parts(path, top):
    """The names from `top` down to `path`, or None when `path` is not an
    absolute path below `top` written with no `.` or `..`."""
    if not isinstance(path, str) or not path.startswith('/'):
        return None
    names = [name for name in path.split('/') if name]
    if not names or any(name in ('.', '..') for name in names):
        return None
    above = [name for name in top.split('/') if name]
    if names[:len(above)] != above or len(names) == len(above):
        return None
    return names[len(above):]


def _close(fd):
    try:
        os.close(fd)
    except OSError:
        pass


def ensure_scratch(deployment, environ=None, top=None):
    """Make the scratch directory when it is absent and check it. Returns
    '' when it is control's folder in the workspace group with mode 3770
    under folders a worker cannot change, else a fixed code. Never raises.
    """
    try:
        return _ensure_scratch(deployment, environ, TOP if top is None
                               else top)
    except Exception:  # noqa: BLE001 - a check that cannot run is a fail
        return 'SCRATCH_DIR_UNCHECKED'


def _ensure_scratch(deployment, environ, top):
    named = ids(deployment)
    if named is None:
        return 'WORKSPACE_GID_NOT_DECLARED'
    control, group = named
    env = os.environ if environ is None else environ
    names = _parts(env.get(SCRATCH_SETTING) or '', top)
    if names is None:
        return 'SCRATCH_DIR_NOT_SET'
    try:
        fd = os.open(top, _DIR_FLAGS)
    except OSError:
        return 'SCRATCH_PARENT_UNSAFE'
    try:
        for name in names[:-1]:
            try:
                below = os.open(name, _DIR_FLAGS, dir_fd=fd)
            except OSError:
                return 'SCRATCH_PARENT_UNSAFE'
            _close(fd)
            fd = below
            st = os.fstat(fd)
            if st.st_uid not in (0, control) or st.st_mode & 0o022:
                return 'SCRATCH_PARENT_UNSAFE'
        # Only control makes it: a folder made by another user would not
        # be control's, and the worker-user item says why.
        opened = worker_file.open_child(
            fd, names[-1], create=os.geteuid() == control,
            shape=worker_file.Shape(control, group, SHARED_MODE))
        if not opened.ok:
            return _code('SCRATCH_DIR', opened.reason)
        # What control moved out of the way of a name it needed (a folder a
        # worker made there first) is removed here, by descriptor.
        worker_file.sweep_aside(opened.data)
        _close(opened.data)
        return ''
    finally:
        _close(fd)


def exchange_problem(deployment, state_dir, environ=None):
    """'' when the exchange root is control's folder in the workspace
    group with mode 0711, else a fixed code. Makes and changes nothing."""
    try:
        named = ids(deployment)
        if named is None:
            return 'WORKSPACE_GID_NOT_DECLARED'
        if not control_state.split(environ):
            return 'EXCHANGE_DIR_UNSET'
        try:
            root = control_state.exchange_root(state_dir, environ)
        except control_state.ControlStateError:
            return 'EXCHANGE_DIR_UNSET'
        opened = worker_file.open_root(root, shape=worker_file.Shape(
            named[0], named[1], EXCHANGE_ROOT_MODE))
        if not opened.ok:
            return _code('EXCHANGE_ROOT', opened.reason)
        _close(opened.data)
        return ''
    except Exception:  # noqa: BLE001 - a check that cannot run is a fail
        return 'EXCHANGE_ROOT_UNCHECKED'


def problem(deployment, state_dir, environ=None, top=None):
    """What the self-check item `worker-dirs` reports: '' or the first
    code of the exchange root and the scratch directory."""
    if deployment.two_user and ids(deployment) is None:
        return ('WORKSPACE_GID_NOT_DECLARED' if deployment.data
                else 'NO_TRUSTED_FILE')
    return (exchange_problem(deployment, state_dir, environ)
            or ensure_scratch(deployment, environ, top))
