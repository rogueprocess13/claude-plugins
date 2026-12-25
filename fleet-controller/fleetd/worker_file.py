"""
Hardened access to files in a directory a worker can write
(control-state-split, design D4).

fleetd reads files a worker wrote (the ticket manifest, the worker's
captured output, the Stop hook's record) and writes into directories a
worker owns (the pipeline log, the heartbeat log, `runs.jsonl`, the anchor,
the stop files). This module is the one way to do either.

Reader:

    read_one_shot(dirfd, name, limit)   a whole file, refused when larger
    read_json(dirfd, name, limit, kind) the same, parsed as JSON data
    read_tail(dirfd, name, window)      the last `window` bytes of a log
    LogLines(path, limit)               a log's lines, one at a time
    log_lines_path / log_text_path      a log as a list of lines / as text

  The name is opened relative to a directory descriptor with `O_NOFOLLOW`
  and `O_NONBLOCK`, then checked with `fstat`: a regular file only. A link,
  FIFO, device, socket or directory is refused; a FIFO cannot block the
  open. Content is data: nothing is evaluated or sourced. Every function
  returns a `Result` with a reason code and never raises.

Writer:

    append_line(dirfd, name, text)            one `O_APPEND` write
    append_control_file(dirfd, name, text)    the same for a file control owns
    write_atomic(dirfd, name, data, mode)     temporary name, then rename
    create_new(dirfd, name, data, mode)       write-once, never replaces
    open_lock(dirfd, name)                    a lock file's descriptor
    append_shared_path, open_shared_path,     a file or folder control's
    make_shared_dir_path                      scripts and a worker both write

  The name is opened with `O_NOFOLLOW`; the target must be a regular file,
  so a symbolic link at the name never sends fleetd's bytes into another
  file. A refused write is skipped: the caller gets a `Result`, one line
  goes to stderr, and nothing is raised.

Hard links. A file with a second hard link is read and written all the
same, with one warning line per file. The link count is a best-effort
check against accidents (a `cp -al` snapshot of a log directory), never a
protection: it can change between the check and the write, and what stops
a user from linking another user's file is the kernel setting
`fs.protected_hardlinks`. A file with no link at all (removed while open)
is not reported. One exception, in a two-user deployment only: a log
control owns is not added to while it has a second link (`hard-link`), and
its ticket is held until the link is gone (`append_refused`, `log_hold.py`).

Each function also has a `*_path` form that takes a path, opens the parent
directory and calls the descriptor form. The parent directory is opened as
it is named: a log directory that is itself a symbolic link works as before.

Directory descriptors: `open_root(path)` opens a root with `O_DIRECTORY |
O_NOFOLLOW` and checks its owner and mode; `open_child(root_fd, name)` opens
a per-ticket directory under it without following a link.

Worker zones (two-user-split, slice P3). In a two-user deployment fleetd
calls `zones_open` at start (`control_state.open_worker_zones`). From then
on, and never without it, every `*_path` form, `open_root` and `LogLines`
resolve a path outside the control directory by descriptor:

  - each zone root is opened once and kept. The root is the deepest folder
    of the configured path that only root or control can rename or replace;
    every folder above it was checked on the way down from `/`;
  - from that descriptor every component is walked without following a
    link: `openat2` with `RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS`, or, where
    the kernel or a seccomp filter has no `openat2`, one `openat` with
    `O_NOFOLLOW` per component. A link at any component is refused
    (`link`), so a worker that swaps a parent folder for a link reaches
    nothing outside its own zone;
  - a path in no configured zone and not in the control directory is
    walked from `/` under the same rule;
  - a zone root whose name now leads to another folder is refused
    (`root-replaced`) until fleetd restarts.

  Writes then have two operations. A file control owns is **created or
  replaced** (`write_atomic`, `create_new`): a new temporary file with an
  explicit mode that is never group- or world-writable whatever the umask,
  its owner checked, then `renameat` in the same descriptor. A file a
  worker owns is **appended to** (`append_line`): never created, never
  replaced, refused unless it is a regular file of the worker's user, or
  the log control created for the ticket: control's own file with exactly
  one link, in the workspace group and group-writable, with no world-write,
  setuid, setgid or execute bit, below a configured zone root
  (`_control_log_reason`). So the owner of a log is never proof of who
  wrote a line in it. A file control owns and keeps adding to has its own call,
  `append_control_file`. The folder a write lands in must belong to root,
  control or the worker and must not be world-writable without the sticky
  bit.

**Not a protection** while fleetd and its workers are one Linux user, which
is every deployment with no deployment file. A worker can then still
replace a parent directory, write the same lines fleetd writes, or change a
file between two reads. What this module removes there is the case where a
planted link or FIFO makes fleetd write into, read from or block on a file
outside the directory it meant.

Stdlib only.
"""

import errno
import io
import json
import os
import re
import secrets
import stat
import sys
import threading
import time
from collections import namedtuple

#: `ok` True: `data` holds the result (bytes, text, parsed JSON, or a file
#: descriptor for `open_lock`/`open_root`/`open_child`). `ok` False:
#: `reason` is one of the codes below and `data` is None.
Result = namedtuple('Result', 'ok data reason')

# Reason codes.
ABSENT = 'absent'              # no such file (or no such directory)
LINK = 'link'                  # a symbolic link at the name
NOT_REGULAR = 'not-regular'    # FIFO, device, socket or directory
HARD_LINK = 'hard-link'        # more than one link: a warning; a refusal only
                               # for a log control owns, two-user deployment
OVERSIZE = 'oversize'          # a one-shot file over its limit
MALFORMED = 'malformed'        # JSON that does not parse
WRONG_TYPE = 'wrong-type'      # JSON whose top level is not the kind asked
NOT_DIRECTORY = 'not-directory'
BAD_OWNER = 'bad-owner'        # a root another user owns
BAD_MODE = 'bad-mode'          # a root other users can write
BAD_GROUP = 'bad-group'        # a folder whose group is not the one named
BAD_NAME = 'bad-name'          # a name with a slash, or `.`/`..`
ROOT_REPLACED = 'root-replaced'  # a zone root's name leads to another folder
ERROR = 'error'                # any other OS error

#: Limits the callers share. A `limit` or `window` of None means these,
#: read at call time.
ONE_SHOT_LIMIT = 1024 * 1024          # a manifest, a hook record
CAPTURE_LIMIT = 64 * 1024 * 1024      # a worker output capture read whole
TAIL_WINDOW = 8 * 1024 * 1024         # the tail of an append log
LOG_READ_LIMIT = 64 * 1024 * 1024     # a log read from its first line
LOG_READ_SETTING = 'FLEET_LOG_READ_LIMIT_MB'
_LOG_CHUNK = 64 * 1024                # the buffer of a line-by-line read

_READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
_APPEND_FLAGS = (os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW
                 | os.O_NONBLOCK | os.O_CLOEXEC)
_DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC

# Refusals and warnings already reported, so a write tried every cycle is
# one line. The set is never emptied: when it is full, one last line says
# so and later new cases are not printed (emptying it would print every
# standing case again, each time it filled).
_reported = set()
_REPORTED_MAX = 512
_reported_full = False
# Hard-link warnings have their own set and limit, so files that were only
# warned about can never use up the room for a real refusal line.
_warned = set()
_WARNED_MAX = 512
_warned_full = False


def _ok(data=None):
    return Result(True, data, '')


def _no(reason):
    return Result(False, None, reason)


class _Refused(OSError):
    """A refusal of the zone walk that has its own reason code."""

    def __init__(self, code):
        super().__init__(errno.EACCES, code)
        self.code = code


def _reason(exc):
    """The reason code for an OSError from an open."""
    if isinstance(exc, _Refused):
        return exc.code
    if exc.errno == errno.ELOOP:
        return LINK
    if exc.errno in (errno.ENOENT,):
        return ABSENT
    if exc.errno in (errno.ENXIO, errno.EISDIR, errno.ENODEV):
        # ENXIO: a FIFO with no reader opened for writing, or a socket.
        return NOT_REGULAR
    if exc.errno == errno.ENOTDIR:
        return NOT_DIRECTORY
    return ERROR


def _name_ok(name):
    """A single path component as text: no slash, not `.` or `..`, and no
    control character (a NUL would make `os.open` raise ValueError)."""
    try:
        name = os.fspath(name)
    except TypeError:
        return False
    if not isinstance(name, str) or not name or name in ('.', '..'):
        return False
    return '/' not in name and not any(
        ord(ch) < 32 or ord(ch) == 127 for ch in name)


def report(action, where, reason):
    """One stderr line for a refused write or read, once per distinct case.

    `where` is a path or a name for the operator; no file content is ever
    printed. Never raises.
    """
    _say((action, str(where), reason),
         f'fleetd: {action} refused ({reason}): {where}')


def warn_hard_link(action, where):
    """One stderr line for a file that has a second hard link, once per
    file. The read or write goes on. Never raises."""
    global _warned_full
    key = str(where)
    if key in _warned or _warned_full:
        return
    line = (f'fleetd: warning: {where} has a second hard link; {action} '
            f'goes on')
    if len(_warned) >= _WARNED_MAX:
        _warned_full = True
        line = (f'fleetd: more than {_WARNED_MAX} files with a second hard '
                f'link reported; further ones are not printed until restart')
    else:
        _warned.add(key)
    try:
        print(line, file=sys.stderr)
    except Exception:  # noqa: BLE001 - a closed stderr stops nothing
        pass


def report_read(what, where, result):
    """`report` for a failed read `Result`, except a file that is simply
    not there. Returns the result, so a call site can wrap its read."""
    if not result.ok and result.reason != ABSENT:
        report(what, where, result.reason)
    return result


def _say(key, line):
    global _reported_full
    if key in _reported or _reported_full:
        return
    if len(_reported) >= _REPORTED_MAX:
        _reported_full = True
        line = (f'fleetd: more than {_REPORTED_MAX} distinct refusals '
                f'reported; further new ones are not printed until restart')
    else:
        _reported.add(key)
    try:
        print(line, file=sys.stderr)
    except Exception:  # noqa: BLE001 - a closed stderr stops nothing
        pass


# ── Worker zones (two-user-split, slice P3) ─────────────────────────────────
#
# Set only in a two-user deployment. None: nothing in this section runs, and
# every function behaves as it did before it existed.
_ZONES = None

_PATH_FLAGS = (getattr(os, 'O_PATH', 0) | os.O_DIRECTORY | os.O_NOFOLLOW
               | os.O_CLOEXEC)

_openat2_mod = None


def _openat2():
    """The module with the `openat2` call, or None when it cannot load.
    Imported on first use: with no deployment file it is never needed."""
    global _openat2_mod
    if _openat2_mod is None:
        try:
            try:
                from fleetd import openat2
            except ImportError:
                import openat2
            _openat2_mod = openat2
        except (ImportError, OSError):
            _openat2_mod = False
    return _openat2_mod or None


def openat2_available():
    """Whether `openat2` works here, asked once. An old kernel has no such
    call and a container's seccomp filter may refuse it; either way the
    walk goes component by component."""
    mod = _openat2()
    return mod is not None and mod.available()


def _open_component(dirfd, name, flags):
    """One folder under `dirfd`, its name not followed when it is a link."""
    try:
        return os.open(name, flags, dir_fd=dirfd)
    except OSError as exc:
        # O_DIRECTORY | O_NOFOLLOW answers ENOTDIR for a link.
        if exc.errno == errno.ENOTDIR and _dir_reason(
                exc, name, dirfd) == LINK:
            raise OSError(errno.ELOOP, os.strerror(errno.ELOOP), name)
        raise


def walk(root_fd, parts, use_openat2=None):
    """A descriptor of the folder `parts` (a list of names) beneath
    `root_fd`. A link at any component raises ELOOP; the kernel never
    leaves the tree under `root_fd`. The caller closes the descriptor."""
    parts = list(parts)
    for part in parts:
        if not _name_ok(part):
            raise _Refused(BAD_NAME)
    if not parts:
        return os.open('.', _DIR_FLAGS, dir_fd=root_fd)
    if openat2_available() if use_openat2 is None else use_openat2:
        return _openat2().open_beneath(root_fd, '/'.join(parts), _DIR_FLAGS)
    here = root_fd
    try:
        for part in parts[:-1]:
            below = _open_component(here, part, _PATH_FLAGS)
            if here != root_fd:
                os.close(here)
            here = below
        return _open_component(here, parts[-1], _DIR_FLAGS | os.O_NOFOLLOW)
    finally:
        if here != root_fd:
            os.close(here)


def _parts(path):
    """The components of `path`, made absolute by its text alone. No link is
    followed on the way, so `a/../b` is `b`."""
    path = os.path.abspath(os.fspath(path))
    if not isinstance(path, str):
        raise TypeError('a text path is needed')
    return tuple(p for p in path.split('/') if p)


def _open_anchor(parts, trusted):
    """(descriptor, depth) of the zone root for a configured path.

    Walked down from `/`. A folder is taken while only a trusted user (root
    or control) can rename or replace it: it is a real folder a trusted user
    owns, and the folder above it is not writable by others, or is sticky
    (then only the owner can rename an entry). The walk stops at the first
    component that is not, so the worker's own folders, a link and a folder
    that does not exist yet are all left to the walk of each use.
    """
    fd = os.open('/', _PATH_FLAGS)
    depth = 0
    try:
        for part in parts:
            above = os.fstat(fd)
            if (above.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
                    and not above.st_mode & stat.S_ISVTX):
                break
            try:
                below = _open_component(fd, part, _PATH_FLAGS)
            except OSError:
                break
            if os.fstat(below).st_uid not in trusted:
                os.close(below)
                break
            os.close(fd)
            fd = below
            depth += 1
        return fd, depth
    except BaseException:
        os.close(fd)
        raise


class _Zones:
    """The open zone roots of one two-user fleetd."""

    def __init__(self, roots, control_root, worker_uid, control_uid, trusted,
                 use_openat2, workspace_gid=None):
        self.worker_uid = worker_uid
        self.control_uid = control_uid
        self.workspace_gid = workspace_gid
        self.owners = {0, control_uid}
        if worker_uid is not None:
            self.owners.add(worker_uid)
        self.use_openat2 = use_openat2
        self.named = [_parts(root) for root in roots]
        self.control = None if control_root is None else _parts(control_root)
        self.exchange = None    # the exchange root's parts (`zones_open`)
        self.anchors = []    # (parts, descriptor, (device, inode))
        seen = set()
        try:
            for parts in [()] + self.named:
                fd, depth = _open_anchor(parts, trusted)
                if parts[:depth] in seen:
                    os.close(fd)
                    continue
                seen.add(parts[:depth])
                st = os.fstat(fd)
                self.anchors.append((parts[:depth], fd,
                                     (st.st_dev, st.st_ino)))
        except BaseException:
            self.close()
            raise
        self.anchors.sort(key=lambda a: -len(a[0]))

    def close(self):
        anchors, self.anchors = self.anchors, []
        for _parts_, fd, _ident in anchors:
            try:
                os.close(fd)
            except OSError:
                pass

    def holds(self, parts):
        """False for a path in the control directory, which is opened as
        before. Every other path is walked, in a configured zone or not."""
        control = self.control
        if control is None or parts[:len(control)] != control:
            return True
        # A configured zone at or below the control root is still a zone.
        return any(parts[:len(zone)] == zone and len(zone) >= len(control)
                   for zone in self.named)

    def configured(self, path):
        """True for a path below a configured zone root and not in the
        control directory. False when no control directory is known: a zone
        may then be control's own folder."""
        try:
            parts = _parts(path)
        except (TypeError, ValueError):
            return False
        control = self.control
        if control is None or parts[:len(control)] == control:
            return False
        return any(parts[:len(zone)] == zone for zone in self.named)

    def in_control(self, dirfd):
        """Whether the open folder is the control directory or is below it,
        by device and inode. `configured` compares names only: a control
        setting that is a link names the same folder by another path. True
        when it cannot be told."""
        if self.control is None:
            return True
        try:
            st = os.stat('/' + '/'.join(self.control))
        except FileNotFoundError:
            return False
        except OSError:
            return True
        control = (st.st_dev, st.st_ino)
        here = None
        try:
            here = os.open('.', _PATH_FLAGS, dir_fd=dirfd)
            last = None
            while True:
                st = os.fstat(here)
                now = (st.st_dev, st.st_ino)
                if now == control:
                    return True
                if now == last:    # `..` of the top folder is itself
                    return False
                last = now
                above = os.open('..', _PATH_FLAGS, dir_fd=here)
                os.close(here)
                here = above
        except OSError:
            return True
        finally:
            if here is not None:
                os.close(here)

    def open_dir(self, path, write=False):
        """A descriptor of the folder `path`. Raises OSError."""
        try:
            parts = _parts(path)
        except (TypeError, ValueError):
            raise _Refused(BAD_NAME)
        for anchor, root_fd, ident in self.anchors:
            if parts[:len(anchor)] == anchor:
                break
        else:
            raise _Refused(ERROR)
        now = os.stat('/' + '/'.join(anchor), follow_symlinks=False)
        if (now.st_dev, now.st_ino) != ident:
            raise _Refused(ROOT_REPLACED)
        fd = walk(root_fd, parts[len(anchor):], self.use_openat2)
        if write:
            try:
                st = os.fstat(fd)
                if st.st_uid not in self.owners:
                    raise _Refused(BAD_OWNER)
                if st.st_mode & stat.S_IWOTH and not st.st_mode & stat.S_ISVTX:
                    raise _Refused(BAD_MODE)
            except OSError:
                os.close(fd)
                raise
        return fd


def zones_open(roots, control_root, worker_uid, control_uid=None,
               trusted=None, use_openat2=None, workspace_gid=None,
               exchange_root=None):
    """Turn the worker-zone rules on for this process.

    `roots`: the folders a worker writes (the log directory, the exchange
    root, the tickets root, `REPOS_ROOT`, the scratch directory), each
    opened once here. `control_root`: control's own directory; paths in it
    are opened as before. `worker_uid`: the user whose files `append_line`
    accepts; None (a deployment file that cannot be trusted) accepts none.
    `workspace_gid`: the group control and the worker share, from the
    deployment file; without it `append_line` accepts no file of control's.
    `exchange_root`: which of the roots is the exchange root, so that a
    ticket's folder in it is made by `open_ticket_folder` and by nothing
    else (`make_shared_dir_path`). `trusted` and `use_openat2` are for tests: the users that may own a zone
    root (root and control by default), and which walk is used.
    """
    global _ZONES
    control_uid = os.geteuid() if control_uid is None else int(control_uid)
    fresh = _Zones([r for r in roots if r], control_root,
                   None if worker_uid is None else int(worker_uid),
                   control_uid,
                   {0, control_uid} if trusted is None else set(trusted),
                   use_openat2,
                   None if workspace_gid is None else int(workspace_gid))
    if exchange_root:
        fresh.exchange = _parts(exchange_root)
    old, _ZONES = _ZONES, fresh
    if old is not None:
        old.close()


def zones_close():
    """Back to the rules of a deployment with no deployment file."""
    global _ZONES
    old, _ZONES = _ZONES, None
    if old is not None:
        old.close()


def zones_active():
    """Whether this process runs in a two-user deployment's zones."""
    return _ZONES is not None


#: The users and the group of a two-user deployment, as `zones_open` got
#: them from the deployment file. `worker_uid` and `workspace_gid` are None
#: when the file does not name them.
ZoneIds = namedtuple('ZoneIds', 'control_uid worker_uid workspace_gid')

#: Owner, group and mode a folder must have, each exactly (slice P4).
Shape = namedtuple('Shape', 'uid gid mode')


def zone_ids():
    """The ids of the two-user deployment this process runs in, or None
    with no deployment file."""
    zones = _ZONES
    if zones is None:
        return None
    return ZoneIds(zones.control_uid, zones.worker_uid, zones.workspace_gid)


def shape_reason(st, shape):
    """Why a folder's `os.stat_result` is not `shape`, or ''. The mode is
    compared whole (the set-group-id and sticky bits included)."""
    if st.st_uid != shape.uid:
        return BAD_OWNER
    if st.st_gid != shape.gid:
        return BAD_GROUP
    if stat.S_IMODE(st.st_mode) != shape.mode:
        return BAD_MODE
    return ''


def _zones_for(path):
    """The zones when `path` must be walked, else None."""
    zones = _ZONES
    if zones is None:
        return None
    try:
        return zones if zones.holds(_parts(path)) else None
    except (TypeError, ValueError):
        return zones


def _in_zone(path):
    return _zones_for(path) is not None


def _judged(path):
    """The path to open for one that is not walked. In a two-user
    deployment that is the path `_zones_for` judged, with `..` taken out by
    its text: opened as written, `<zone>/link/../../control/f` would be
    judged as control's and then followed through the worker's link."""
    if _ZONES is None:
        return path
    return os.path.abspath(path)


# ── Directory descriptors ───────────────────────────────────────────────────

def _dir_reason(exc, name, dirfd):
    """The reason a directory open failed. `O_DIRECTORY | O_NOFOLLOW` on a
    symbolic link answers ENOTDIR, so the name is looked at once more (not
    followed) to tell a link from a plain file."""
    if exc.errno == errno.ENOTDIR:
        try:
            st = os.stat(name, dir_fd=dirfd, follow_symlinks=False)
            if stat.S_ISLNK(st.st_mode):
                return LINK
        except OSError:
            pass
    return _reason(exc)


def open_root(path, owner_uid=None, private=False, shape=None):
    """Open a root directory. `data` is the descriptor; the caller closes it.

    `O_DIRECTORY | O_NOFOLLOW`: a root that is a symbolic link is refused.
    Its owner must be the caller's user (or `owner_uid`), and other users
    must not be able to write it unless the sticky bit is set. With
    `private=True` (the control root) neither group nor other may write it,
    sticky bit or not. Group write is otherwise allowed: a two-user layout
    shares the exchange root through a group.

    In a worker zone (`zones_open`) no component of the path may be a link,
    and root's and the worker's folders are accepted too.

    With `shape` (a `Shape`: the exchange root of a two-user deployment)
    the rule above is replaced: the owner, the group and the whole mode
    must be exactly the ones named (`bad-owner`, `bad-group`, `bad-mode`).
    """
    zones = _zones_for(path)
    try:
        if zones is not None:
            fd = zones.open_dir(path)
        else:
            fd = os.open(_judged(os.fspath(path)),
                         _DIR_FLAGS | os.O_NOFOLLOW)
    except OSError as exc:
        return _no(_reason(exc) if zones is not None
                   else _dir_reason(exc, os.fspath(path), None))
    try:
        st = os.fstat(fd)
        if shape is not None:
            why = shape_reason(st, shape)
            if why:
                os.close(fd)
                return _no(why)
            return _ok(fd)
        allowed = {os.geteuid()}
        if zones is not None and not private:
            allowed |= zones.owners
        if owner_uid is not None:
            allowed.add(int(owner_uid))
        if st.st_uid not in allowed:
            os.close(fd)
            return _no(BAD_OWNER)
        if private and st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
            os.close(fd)
            return _no(BAD_MODE)
        if st.st_mode & stat.S_IWOTH and not st.st_mode & stat.S_ISVTX:
            os.close(fd)
            return _no(BAD_MODE)
    except (OSError, ValueError):
        try:
            os.close(fd)
        except OSError:
            pass
        return _no(ERROR)
    return _ok(fd)


def open_child(root_fd, name, create=False, mode=0o700, shape=None):
    """Open the directory `name` under `root_fd` without following a link.

    With `create`, the directory is made first when it is absent. `data` is
    the descriptor; the caller closes it.

    With `shape` (a `Shape`: a ticket's folder in a two-user deployment)
    the folder must have exactly that owner, group and mode. With `create`
    too, a folder that is absent is made private (0700) and then given the
    group and the mode, and a folder the named owner already owns gets them
    again when they differ (a start that stopped half way); the result is
    read back, because a set-group-id bit can be dropped without an error.
    A folder of any other owner is refused and never changed.
    """
    if not _name_ok(name):
        return _no(BAD_NAME)
    if create:
        try:
            os.mkdir(name, 0o700 if shape is not None else mode,
                     dir_fd=root_fd)
        except FileExistsError:
            pass
        except OSError as exc:
            return _no(_reason(exc))
    try:
        fd = os.open(name, _DIR_FLAGS | os.O_NOFOLLOW, dir_fd=root_fd)
    except OSError as exc:
        return _no(_dir_reason(exc, name, root_fd))
    if shape is None:
        return _ok(fd)
    try:
        why = _shape_apply(fd, shape, create)
    except OSError as exc:
        why = _reason(exc)
    if why:
        try:
            os.close(fd)
        except OSError:
            pass
        return _no(why)
    return _ok(fd)


def _shape_apply(fd, shape, repair):
    """'' when the folder behind `fd` has `shape`, else the reason. With
    `repair`, a folder the named owner owns is first given the group and
    the mode. Only the owner of a folder (or root) can do either, and a
    user that is not in the group cannot give it: the read back decides."""
    st = os.fstat(fd)
    if st.st_uid != shape.uid:
        return BAD_OWNER
    if repair and shape_reason(st, shape):
        try:
            if st.st_gid != shape.gid:
                os.fchown(fd, -1, shape.gid)
            os.fchmod(fd, shape.mode)
        except OSError:
            pass
        st = os.fstat(fd)
    return shape_reason(st, shape)


def _open_parent(path):
    """(descriptor of the parent directory, file name) for a path that is
    about to be written, or (None, Result) when the parent cannot be
    opened. The parent is opened as named, links in it followed: only the
    last name is guarded. In a worker zone no component may be a link and
    the folder's owner and mode are checked."""
    path = os.fspath(path)
    parent, name = os.path.split(path)
    if not _name_ok(name):
        return None, _no(BAD_NAME)
    try:
        zones = _zones_for(path)
        if zones is not None:
            return zones.open_dir(parent, write=True), name
        return os.open(_judged(parent or '.'), _DIR_FLAGS), name
    except OSError as exc:
        return None, _no(ABSENT if exc.errno == errno.ENOENT
                         else _reason(exc))
    except ValueError:
        return None, _no(BAD_NAME)


def _with_parent(path, call):
    dirfd, name = _open_parent(path)
    if dirfd is None:
        if _in_zone(path):
            # A skipped write is never silent in a two-user deployment.
            report('write', path, f'parent folder: {name.reason}')
        return name
    try:
        return call(dirfd, name)
    finally:
        try:
            os.close(dirfd)
        except OSError:
            pass


# ── One directory open per pass ─────────────────────────────────────────────
#
# A path read opens the file's parent directory and then the file relative
# to it. fleetd reads many files of one directory in one cycle (the log
# directory), so inside a pass the directory descriptor is kept and used
# again. What is guarded does not change: every file is still opened by its
# last name with O_NOFOLLOW relative to a descriptor of its parent, and the
# parent is still the directory as named (links in it followed). The one
# difference is when the parent was resolved: at most `DIR_PASS_SECS` ago,
# in the same pass and the same thread, instead of at this read. A
# directory that is renamed away and replaced inside that time is read as
# it was. Reads and probes only; a write always opens its parent afresh.

#: A kept directory descriptor older than this is opened again.
DIR_PASS_SECS = 2.0
_DIR_PASS = threading.local()


def _dir_pass_close():
    kept = getattr(_DIR_PASS, 'kept', None)
    _DIR_PASS.kept = None
    _DIR_PASS.memo = None
    for fd, _when in (kept or {}).values():
        try:
            os.close(fd)
        except OSError:
            pass


def dir_pass_begin():
    """Start a pass in this thread (ending one that is open). fleetd's main
    loop calls it at the top of each cycle."""
    _dir_pass_close()
    _DIR_PASS.kept = {}
    _DIR_PASS.memo = {}
    _DIR_PASS.depth = 1


def dir_pass_end():
    """End this thread's pass and close what it kept."""
    _dir_pass_close()
    _DIR_PASS.depth = 0


class dir_pass:
    """`with dir_pass():` keeps each parent directory open for the block.
    May be nested, and used inside `dir_pass_begin`/`dir_pass_end`."""

    def __enter__(self):
        depth = getattr(_DIR_PASS, 'depth', 0)
        if depth <= 0 or getattr(_DIR_PASS, 'kept', None) is None:
            _DIR_PASS.kept = {}
            _DIR_PASS.memo = {}
            depth = 0
        _DIR_PASS.depth = depth + 1
        return self

    def __exit__(self, *exc):
        _DIR_PASS.depth = getattr(_DIR_PASS, 'depth', 1) - 1
        if _DIR_PASS.depth <= 0:
            dir_pass_end()
        return False


def pass_memo(key, make):
    """`make()`, or the answer it gave for `key` earlier in this thread's
    pass when that is at most `DIR_PASS_SECS` old. With no pass open it is
    `make()` every time. For a value that does not change inside a cycle
    (the resolved log directory); `key` must hold everything it depends
    on."""
    memo = getattr(_DIR_PASS, 'memo', None)
    if memo is None:
        return make()
    now = time.monotonic()
    have = memo.get(key)
    if have is not None and now - have[1] <= DIR_PASS_SECS:
        return have[0]
    value = make()
    memo[key] = (value, now)
    return value


def _kept_parent(parent):
    """(descriptor, kept) for a parent directory: the pass's descriptor
    when a pass is open, else a new one the caller closes. Raises OSError
    as `os.open` does."""
    kept = getattr(_DIR_PASS, 'kept', None)
    if kept is None:
        return _open_read_dir(parent), False
    now = time.monotonic()
    have = kept.get(parent)
    if have is not None:
        if now - have[1] <= DIR_PASS_SECS:
            return have[0], True
        del kept[parent]
        try:
            os.close(have[0])
        except OSError:
            pass
    fd = _open_read_dir(parent)
    kept[parent] = (fd, now)
    return fd, True


def _open_read_dir(parent):
    """A descriptor of the directory a read is about to happen in. In a
    worker zone it is walked to without following a link."""
    zones = _zones_for(parent or '.')
    if zones is not None:
        return zones.open_dir(parent or '.')
    return os.open(_judged(parent or '.'), _DIR_FLAGS)


def _with_parent_read(path, call):
    """`_with_parent` for a read: the parent comes from the pass."""
    try:
        text = os.fspath(path)
        parent, name = os.path.split(text)
        if not _name_ok(name):
            return _no(BAD_NAME)
        dirfd, kept = _kept_parent(parent)
    except OSError as exc:
        return _no(ABSENT if exc.errno == errno.ENOENT else _reason(exc))
    except ValueError:
        return _no(BAD_NAME)
    try:
        return call(dirfd, name)
    finally:
        if not kept:
            try:
                os.close(dirfd)
            except OSError:
                pass


# ── Reader ──────────────────────────────────────────────────────────────────

def _open_regular(dirfd, name):
    """Open `name` for reading. (fd, stat) or (None, Result)."""
    if not _name_ok(name):
        return None, _no(BAD_NAME)
    try:
        fd = os.open(name, _READ_FLAGS, dir_fd=dirfd)
    except OSError as exc:
        return None, _no(_reason(exc))
    try:
        st = os.fstat(fd)
    except OSError:
        os.close(fd)
        return None, _no(ERROR)
    if not stat.S_ISREG(st.st_mode):
        os.close(fd)
        return None, _no(NOT_REGULAR)
    return fd, st


def _read_upto(fd, count):
    """At most `count` bytes from the descriptor's position."""
    chunks = []
    left = count
    while left > 0:
        chunk = os.read(fd, min(left, 1024 * 1024))
        if not chunk:
            break
        chunks.append(chunk)
        left -= len(chunk)
    return b''.join(chunks)


def read_one_shot(dirfd, name, limit=None, where=None):
    """The whole file as bytes. A file over `limit` bytes is refused, and at
    most `limit` + 1 bytes are read even when the file grows meanwhile. A
    file with a second hard link is read, with one warning line."""
    if limit is None:
        limit = ONE_SHOT_LIMIT
    fd, st = _open_regular(dirfd, name)
    if fd is None:
        return st
    try:
        if st.st_nlink > 1:
            warn_hard_link('the read', where or name)
        if st.st_size > limit:
            return _no(OVERSIZE)
        data = _read_upto(fd, limit + 1)
        if len(data) > limit:
            return _no(OVERSIZE)
        return _ok(data)
    except OSError:
        return _no(ERROR)
    finally:
        os.close(fd)


def read_text(dirfd, name, limit=None, where=None):
    """`read_one_shot`, decoded as UTF-8 (bad bytes replaced)."""
    result = read_one_shot(dirfd, name, limit, where)
    if not result.ok:
        return result
    return _ok(result.data.decode('utf-8', errors='replace'))


_SURROGATE = re.compile('[\ud800-\udfff]')
_SURROGATE_ESCAPE = re.compile(r'\\u[dD][89a-fA-F]')


def _encodable(value):
    """`value` with every lone surrogate in a key or a text replaced by
    U+FFFD. JSON can hold one (`"\\ud800"`), and the first `encode`, SQL
    statement or command line it reaches would raise."""
    if isinstance(value, str):
        return _SURROGATE.sub('\ufffd', value)
    if isinstance(value, list):
        return [_encodable(item) for item in value]
    if isinstance(value, dict):
        return {_encodable(key): _encodable(item)
                for key, item in value.items()}
    return value


def parse_json(text):
    """`json.loads` for text a worker wrote: no lone surrogate is left in
    it. Raises what `json.loads` raises (ValueError, RecursionError)."""
    data = json.loads(text)
    if _SURROGATE_ESCAPE.search(text) or _SURROGATE.search(text):
        data = _encodable(data)
    return data


def json_object(text):
    """One line or file a worker wrote, parsed: a dict, or None for text
    that does not parse, is nested too deeply, or is valid JSON and no
    object. The fields can still be of any type: check one before it is a
    dict key, looked up in a set, or given to SQL or a command line. A lone
    surrogate is replaced (`parse_json`)."""
    try:
        data = parse_json(text)
    except (ValueError, TypeError, RecursionError):
        return None
    return data if isinstance(data, dict) else None


def read_json(dirfd, name, limit=None, kind=dict, where=None):
    """The file parsed as JSON. Refused when it does not parse (`malformed`)
    or its top level is not a `kind` (`wrong-type`). `kind=None` accepts
    any top level."""
    result = read_one_shot(dirfd, name, limit, where)
    if not result.ok:
        return result
    try:
        data = parse_json(result.data.decode('utf-8'))
    except (ValueError, RecursionError):
        return _no(MALFORMED)
    if kind is not None and not isinstance(data, kind):
        return _no(WRONG_TYPE)
    return _ok(data)


def read_tail(dirfd, name, window=None, where=None):
    """The last `window` bytes of an append log, as bytes.

    A file no larger than the window is returned whole. For a larger one the
    read starts `window` bytes before the size seen at open; whatever is
    appended during the read is not waited for. The caller drops the first,
    possibly partial, line when `Result.reason` is `'tail'`.
    """
    return _read_tail(dirfd, name, window, where)[0]


def _read_tail(dirfd, name, window, where):
    """`read_tail`, and whether the window starts on a line start: (Result,
    whole). `whole` is True for a file read whole and for a cut that falls
    directly after a newline, so the first line of the window is a whole
    line of the file."""
    if window is None:
        window = TAIL_WINDOW
    fd, st = _open_regular(dirfd, name)
    if fd is None:
        return st, True
    try:
        if st.st_nlink > 1:
            warn_hard_link('the read', where or name)
        cut = st.st_size > window
        whole = True
        if cut:
            # One byte before the window says whether the cut is on a line
            # start.
            os.lseek(fd, st.st_size - window - 1, os.SEEK_SET)
            whole = _read_upto(fd, 1) == b'\n'
        data = _read_upto(fd, window)
        return Result(True, data, 'tail' if cut else ''), whole
    except OSError:
        return _no(ERROR), True
    finally:
        os.close(fd)


def read_tail_text(dirfd, name, window=None, where=None):
    """`read_tail` as text. When the file was cut inside a line, that
    partial first line is dropped, so every line returned is a whole line
    of the file. A cut that falls on a line start drops nothing."""
    result, whole = _read_tail(dirfd, name, window, where)
    if not result.ok:
        return result
    data = result.data
    if result.reason == 'tail' and not whole:
        newline = data.find(b'\n')
        data = data[newline + 1:] if newline >= 0 else b''
    return Result(True, data.decode('utf-8', errors='replace'),
                  result.reason)


def read_capture_text(dirfd, name, window=None, limit=None, where=None):
    """A worker's output capture as text: `read_tail_text`, except when the
    file was cut and the window holds no whole line. That is a capture that
    is one long line (a single JSON envelope): its tail alone cannot be
    parsed, so the whole file is read, up to `limit` bytes (`CAPTURE_LIMIT`).
    A longer one is refused as `oversize`."""
    result = read_tail_text(dirfd, name, window, where)
    if not result.ok or result.reason != 'tail' or result.data.strip():
        return result
    whole = read_text(dirfd, name,
                      CAPTURE_LIMIT if limit is None else limit, where)
    return whole


def read_one_shot_path(path, limit=None):
    return _with_parent_read(
        path, lambda d, n: read_one_shot(d, n, limit, where=path))


def read_text_path(path, limit=None):
    return _with_parent_read(path, lambda d, n: read_text(d, n, limit, where=path))


def read_json_path(path, limit=None, kind=dict):
    return _with_parent_read(
        path, lambda d, n: read_json(d, n, limit, kind, where=path))


def read_tail_text_path(path, window=None):
    return _with_parent_read(
        path, lambda d, n: read_tail_text(d, n, window, where=path))


def read_capture_text_path(path, window=None, limit=None):
    return _with_parent_read(
        path, lambda d, n: read_capture_text(d, n, window, limit, where=path))


def read_from_path(path, offset, limit=None, whole=True):
    """What an append log holds from byte `offset` on: a `Result` whose data
    is (start, bytes). One descriptor gives the size and the bytes. `start`
    is `offset`, or 0 when the file is shorter than that (it was cut or
    replaced). A file over `limit` (default `log_read_limit()`) is refused;
    with `whole=False` it is not, and at most `limit` bytes are read."""
    limit = log_read_limit() if limit is None else limit

    def call(dirfd, name):
        fd, st = _open_regular(dirfd, name)
        if fd is None:
            return st
        try:
            if whole and st.st_size > limit:
                return _no(OVERSIZE)
            start = offset if st.st_size >= offset else 0
            os.lseek(fd, start, os.SEEK_SET)
            return _ok((start, _read_upto(
                fd, min(st.st_size - start, limit))))
        except OSError:
            return _no(ERROR)
        finally:
            os.close(fd)

    try:
        return _with_parent_read(path, call)
    except (OSError, TypeError, ValueError):
        return _no(ERROR)


# ── Logs read from the first line ───────────────────────────────────────────
#
# A count, a sum or a "which came last" over a whole log cannot use the tail
# window. These readers open the log once, with the same refusals as every
# other reader, and stop at a byte limit (`FLEET_LOG_READ_LIMIT_MB`, 64 by
# default). Text is UTF-8 with bad bytes replaced; line ends are read as a
# text-mode `open()` reads them, so honest input gives what `for line in f`
# and `Path.read_text().splitlines()` gave.

_limit_cache = None


def log_read_limit(environ=None):
    """The byte limit for a log read from its first line. Read from
    `FLEET_LOG_READ_LIMIT_MB` once per process (a whole number of MiB, 1 or
    more); a value that is not one gives the default and one stderr line.
    A call with `environ` reads that mapping and caches nothing."""
    global _limit_cache
    if environ is None and _limit_cache is not None:
        return _limit_cache
    raw = (os.environ if environ is None else environ).get(LOG_READ_SETTING)
    limit = LOG_READ_LIMIT
    if raw is not None and str(raw).strip() != '':
        text = str(raw).strip()
        # At most 12 digits: a longer string is not a size anyone means,
        # and int() of a very long digit string raises.
        if (text.isascii() and text.isdigit() and len(text) <= 12
                and int(text) >= 1):
            limit = int(text) * 1024 * 1024
        else:
            _say(('log-read-limit', text[:40]),
                 f'fleetd: {LOG_READ_SETTING} is not a whole number of MiB, '
                 f'1 or more; the default {LOG_READ_LIMIT // (1024 * 1024)} '
                 f'is used')
    if environ is None:
        _limit_cache = limit
    return limit


class _CappedRaw(io.RawIOBase):
    """The descriptor as a raw stream that gives at most `limit` + 1 bytes.
    `over` is set once the byte after the limit was read; `failed` when a
    read raised. Neither raises to the reader above."""

    def __init__(self, fd, limit):
        super().__init__()
        self._fd = fd
        self._left = limit + 1
        self.over = False
        self.failed = False

    def readable(self):
        return True

    def readinto(self, buf):
        if self._left <= 0 or self._fd is None:
            return 0
        try:
            data = os.read(self._fd, min(len(buf), self._left))
        except OSError:
            self.failed = True
            return 0
        self._left -= len(data)
        if self._left <= 0:
            self.over = True
        buf[:len(data)] = data
        return len(data)

    def close(self):
        if self._fd is not None:
            try:
                os.close(self._fd)
            except OSError:
                pass
            self._fd = None
        super().close()


# The newest reason each log path was refused for, kept so that the
# supervisor can hold the ticket the file belongs to (see `unreadable()`).
# A path leaves the table at its next good read, or when it is gone. A full
# table drops the entry that was refused longest ago (a file nobody reads
# any more), never the new refusal.
_unreadable = {}
_UNREADABLE_MAX = 512
_unreadable_lock = threading.Lock()


def _note(path, reason):
    try:
        key = os.fspath(path)
    except TypeError:
        return
    if not isinstance(key, str):
        return
    with _unreadable_lock:
        _unreadable.pop(key, None)  # noted again: the newest entry
        if reason in ('', ABSENT):
            return
        while len(_unreadable) >= _UNREADABLE_MAX:
            del _unreadable[next(iter(_unreadable))]
        _unreadable[key] = reason


def unreadable():
    """{path: reason} for every log a reader of this module refused and has
    not read since. A missing file is never in it."""
    with _unreadable_lock:
        return dict(_unreadable)


# Logs `append_line` did not add to because of a second hard link. Kept
# until the hold module has told the operator: a worker that links the log
# and removes the link again must not silence fleetd without a notice.
_append_refused = {}


def append_refused():
    """{path: reason} for every log an append was refused for and
    `forget_append_refused` was not called for since."""
    return dict(_append_refused)


def forget_append_refused(path):
    _append_refused.pop(str(path), None)


class LogLines:
    """The lines of a log, one at a time, in constant memory.

        log = LogLines(path)
        for line in log:        # as `for line in open(path)` gives them
            ...
        if log.reason:          # '' when the whole file was read
            ...                 # absent, link, not-regular, oversize, error

    The file is opened when the object is made, so `reason` is already set
    for a file that is not there or is refused. `oversize` can also come
    during the loop, when the file grew past the limit: a caller that sums
    or counts must check `reason` after the loop and drop its partial
    result. Nothing here raises. `newline` is the `open()` argument: None
    turns CR LF and CR into LF, '' keeps them. `owner`: a user id; a file
    of any other owner is refused (`bad-owner`), and so is one its group or
    others may write (`bad-mode`; on a file with an access control list the
    group's write bit is the list's mask), judged on the open file.
    """

    def __init__(self, path, limit=None, newline=None, what='log read',
                 errors='replace', owner=None):
        self.path = path
        self.reason = ''
        self._text = None
        self._raw = None
        self._what = what
        self._errors = errors
        self._owner = owner
        limit = log_read_limit() if limit is None else limit
        try:
            opened = _with_parent_read(
                path, lambda d, n: self._open(d, n, limit, newline))
        except (OSError, TypeError, ValueError):
            opened = _no(ERROR)
        if not opened.ok:
            self._refuse(opened.reason)

    def _open(self, dirfd, name, limit, newline):
        fd, st = _open_regular(dirfd, name)
        if fd is None:
            return st
        if self._owner is not None and st.st_uid != self._owner:
            os.close(fd)
            return _no(BAD_OWNER)
        if self._owner is not None and st.st_mode & 0o022:
            os.close(fd)
            return _no(BAD_MODE)
        if st.st_nlink > 1:
            warn_hard_link('the read', self.path)
        if st.st_size > limit:
            os.close(fd)
            return _no(OVERSIZE)
        self._raw = _CappedRaw(fd, limit)
        self._text = io.TextIOWrapper(
            io.BufferedReader(self._raw, _LOG_CHUNK), encoding='utf-8',
            errors=self._errors, newline=newline)
        return _ok()

    def _refuse(self, reason):
        self.reason = reason
        self.close()
        _note(self.path, reason)
        if reason != ABSENT:
            report(self._what, self.path, reason)

    @property
    def ok(self):
        return not self.reason

    def _settle(self):
        """After the last read: the reason, when the stream was cut."""
        raw = self._raw
        if raw is not None and raw.over:
            self._refuse(OVERSIZE)
        elif raw is not None and raw.failed:
            self._refuse(ERROR)
        else:
            self.close()
            _note(self.path, '')

    def __iter__(self):
        text = self._text
        if text is None:
            return
        try:
            for line in text:
                yield line
        except (OSError, ValueError):
            self._refuse(ERROR)
            return
        self._settle()

    def read(self):
        """The rest of the file as one text, or None when it is refused."""
        text = self._text
        if text is None:
            return None
        try:
            data = text.read()
        except UnicodeDecodeError:
            # Only with errors='strict': the caller asked for "no text"
            # when the bytes are not UTF-8. The file itself can be read, so
            # this is no refusal: nothing is noted and no ticket is held.
            self.reason = MALFORMED
            self.close()
            return None
        except (OSError, ValueError, MemoryError):
            self._refuse(ERROR)
            return None
        self._settle()
        return None if self.reason else data

    def close(self):
        text, self._text = self._text, None
        if text is not None:
            try:
                text.close()
            except (OSError, ValueError):
                pass

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()
        return False


def log_text_path(path, limit=None, newline=None, what='log read',
                  errors='replace', owner=None):
    """The whole log as text: what `Path.read_text()` gave for honest
    input. Refused over the limit; the text is held in memory, so use
    `LogLines` for a count or a sum. `errors='strict'` gives `malformed`
    (no hold, no note) for bytes that are not UTF-8. `owner`: see
    `LogLines`."""
    log = LogLines(path, limit, newline, what, errors=errors, owner=owner)
    data = log.read()
    if data is None:
        return _no(log.reason or ERROR)
    return _ok(data)


def log_lines_path(path, limit=None, what='log read'):
    """The whole log as a list of lines without their line ends: what
    `Path.read_text().splitlines()` gave for honest input."""
    result = log_text_path(path, limit, None, what)
    if not result.ok:
        return result
    return _ok(result.data.splitlines())


def log_lines(path, limit=None, what='log read'):
    """`log_lines_path` for a caller whose "cannot read" value is no lines:
    a list, empty for no path, a missing file and a refused one."""
    if not path:
        return []
    result = log_lines_path(path, limit, what)
    return result.data if result.ok else []


def log_tail_lines(path, window=None, what='log read'):
    """The lines of the log's last `window` bytes (`read_tail_text`), for a
    reader whose answer is at the end of the file. A list, empty for no
    path, a missing file and a refused one. A refusal is reported and
    noted for `unreadable()`; a good read clears no note, because the tail
    of a log over the read limit is still readable."""
    if not path:
        return []
    try:
        result = read_tail_text_path(path, window)
    except (OSError, TypeError, ValueError):
        result = _no(ERROR)
    if not result.ok:
        _note(path, result.reason)
        if result.reason != ABSENT:
            report(what, path, result.reason)
        return []
    return result.data.splitlines()


def _probe_name(dirfd, name, limit, zones=None):
    """One name, without opening it: `lstat` (a link is never followed) and
    an access check. The reasons are the reader's own."""
    if not _name_ok(name):
        return _no(BAD_NAME)
    try:
        st = os.stat(name, dir_fd=dirfd, follow_symlinks=False)
    except OSError as exc:
        return _no(_reason(exc))
    if stat.S_ISLNK(st.st_mode):
        return _no(LINK)
    if not stat.S_ISREG(st.st_mode):
        return _no(NOT_REGULAR)
    try:
        if not os.access(name, os.R_OK, dir_fd=dirfd):
            return _no(ERROR)
    except (OSError, NotImplementedError):
        pass
    if st.st_size > limit:
        return _no(OVERSIZE)
    if (zones is not None and st.st_nlink > 1
            and st.st_uid == zones.control_uid
            and st.st_uid != zones.worker_uid):
        # fleetd may not add to it (`append_line`), so its ticket waits.
        return _no(HARD_LINK)
    return _ok(st.st_size)


def probe_log_paths(paths, limit=None):
    """`probe_log_path` for several files: one `Result` per path, in order.
    A directory is opened once for all the files in it, and no file is
    opened, so a probe of a ticket's files costs one open."""
    limit = log_read_limit() if limit is None else limit
    results = {}
    dirs = {}
    close = []
    try:
        for path in paths:
            try:
                text = os.fspath(path)
                parent, name = os.path.split(text)
                if not _name_ok(name):
                    result = _no(BAD_NAME)
                else:
                    if parent not in dirs:
                        try:
                            dirs[parent], kept = _kept_parent(parent)
                            if not kept:
                                close.append(dirs[parent])
                        except OSError as exc:
                            dirs[parent] = _no(
                                ABSENT if exc.errno == errno.ENOENT
                                else _reason(exc))
                    dirfd = dirs[parent]
                    result = (dirfd if isinstance(dirfd, Result)
                              else _probe_name(dirfd, name, limit,
                                               _zones_for(text)))
            except (OSError, TypeError, ValueError):
                result = _no(ERROR)
            results[id(path)] = result
            _note(path, '' if result.ok else result.reason)
    finally:
        for dirfd in close:
            try:
                os.close(dirfd)
            except OSError:
                pass
    return [results[id(path)] for path in paths]


def probe_log_path(path, limit=None):
    """Whether a log could be read now, without opening it: `Result` with
    `data` the size in bytes, or the reason. A missing file is `absent`."""
    return probe_log_paths([path], limit)[0]


# ── Writer ──────────────────────────────────────────────────────────────────

def _to_bytes(data):
    if isinstance(data, bytes):
        return data
    try:
        return str(data).encode('utf-8')
    except UnicodeEncodeError:
        return str(data).encode('utf-8', errors='replace')


def _write_all(fd, data):
    view = memoryview(data)
    while view:
        written = os.write(fd, view)
        view = view[written:]


def _open_for_write(dirfd, name, flags, mode, where=None, warn=True):
    """Open a regular file for writing. (fd, None) or (None, Result). A
    second hard link is one warning line, not a refusal. `warn=False`: the
    caller has more checks to make and warns itself when it goes on."""
    if not _name_ok(name):
        return None, _no(BAD_NAME)
    try:
        fd = os.open(name, flags, mode, dir_fd=dirfd)
    except OSError as exc:
        return None, _no(_reason(exc))
    try:
        st = os.fstat(fd)
    except OSError:
        os.close(fd)
        return None, _no(ERROR)
    if not stat.S_ISREG(st.st_mode):
        os.close(fd)
        return None, _no(NOT_REGULAR)
    if warn and st.st_nlink > 1:
        warn_hard_link('the write', where or name)
    return fd, None


def _append_all(fd, text):
    try:
        _write_all(fd, _to_bytes(text))
        return _ok()
    except OSError:
        return _no(ERROR)
    finally:
        os.close(fd)


def _control_log_reason(st, zones):
    """'' when `append_line` may add to this open file of control's, else
    the reason. It is the log control created for the ticket: in the shared
    group and writable by it, so a worker writes there too. That control
    owns it therefore says nothing about who wrote a line."""
    if st.st_nlink > 1:
        return HARD_LINK
    if st.st_nlink < 1:
        return ABSENT    # removed while it was opened
    if zones.workspace_gid is None or st.st_gid != zones.workspace_gid:
        return BAD_OWNER
    if (not st.st_mode & stat.S_IWGRP
            or st.st_mode & (stat.S_IWOTH | stat.S_ISUID | stat.S_ISGID
                             | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)):
        return BAD_MODE
    return ''


def _open_worker_file(dirfd, name, flags, where, control_log=False):
    """Open a file the worker owns and keeps writing, for `append_line` and
    `open_lock` in a two-user deployment. Never created; refused unless it
    is a regular file of the worker's user. With `control_log` (a log line
    below a configured zone root) control's own log is taken too
    (`_control_log_reason`). (fd, None) or (None, Result); every refusal is
    reported."""
    fd, refused = _open_for_write(
        dirfd, name, flags & ~(os.O_CREAT | os.O_EXCL), 0, where, warn=False)
    if fd is not None:
        zones = _ZONES
        reason = BAD_OWNER
        try:
            st = os.fstat(fd)
            if zones is not None:
                if (zones.worker_uid is not None
                        and st.st_uid == zones.worker_uid):
                    reason = ''
                elif (control_log and st.st_uid == zones.control_uid
                      and not zones.in_control(dirfd)):
                    reason = _control_log_reason(st, zones)
        except OSError:
            reason = ERROR
        if not reason:
            if st.st_nlink > 1:
                warn_hard_link('the write', where or name)
            return fd, None
        os.close(fd)
        refused = _no(reason)
        if reason == HARD_LINK and len(_append_refused) < _UNREADABLE_MAX:
            _append_refused[str(where or name)] = reason
    report('append', where or name, refused.reason)
    return None, refused


def _warn_links(fd, where):
    """The hard-link line for an open file that passed every check."""
    try:
        if os.fstat(fd).st_nlink > 1:
            warn_hard_link('the write', where)
    except OSError:
        pass


def append_control_file(dirfd, name, text, mode=0o640, where=None):
    """Append `text` to a file control owns in a worker zone (the observer's
    event log). Created when absent with `mode`, never group- or
    world-writable whatever the umask. An existing file is refused unless it
    is a regular file of this process's user that no one else can write: a
    file a worker put at the name is never added to."""
    flags = (os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK
             | os.O_CLOEXEC)
    fd, refused = _open_for_write(dirfd, name, flags, 0, where, warn=False)
    if fd is None and refused.reason == ABSENT:
        fd, refused = _open_for_write(
            dirfd, name, flags | os.O_CREAT | os.O_EXCL, 0o600, where)
        if fd is not None:
            try:
                os.fchmod(fd, _closed_mode(mode))
            except OSError:
                os.close(fd)
                return _no(ERROR)
    if fd is not None and not _is_controls(fd):
        os.close(fd)
        fd, refused = None, _no(BAD_OWNER)
    if fd is None:
        report('append', where or name, refused.reason)
        return refused
    _warn_links(fd, where or name)
    return _append_all(fd, text)


def append_line(dirfd, name, text, mode=0o666, where=None, zone=None,
                control_log=False):
    """Append `text` to `name` with one `O_APPEND` write.

    In a two-user deployment this is the append to a file the **worker**
    owns: never created, refused for any other owner (`_open_worker_file`).
    The one addition is the log control created for the ticket, in the
    workspace group (`_control_log_reason`); only the `_path` form, which
    knows the path, asks for it (`control_log`). `zone=False` (the `_path`
    form, for a path in the control directory) keeps the rule below.

    The file is created when absent, with `mode` under the process umask,
    as a plain `open(path, 'a')` creates it. `text` is written as given: the
    caller supplies the newline. A refused target (`link`, `not-regular`)
    is reported once on stderr; a missing directory is not, because that
    was silent before.
    """
    if _ZONES is not None and zone is not False:
        fd, refused = _open_worker_file(dirfd, name, _APPEND_FLAGS, where,
                                        control_log)
        return refused if fd is None else _append_all(fd, text)
    fd, refused = _open_for_write(dirfd, name, _APPEND_FLAGS, mode, where)
    if fd is None:
        if refused.reason in (LINK, NOT_REGULAR):
            report('write', where or name, refused.reason)
        return refused
    return _append_all(fd, text)


def open_lock(dirfd, name, mode=0o644, where=None, zone=None):
    """Open (creating when absent) a lock file. `data` is the descriptor,
    for `fcntl.flock`; the caller closes it. Never follows a link. In a
    two-user deployment a lock in a worker zone is the worker's file, under
    the rule of `append_line`."""
    flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | (
        os.O_CLOEXEC)
    if _ZONES is not None and zone is not False:
        fd, refused = _open_worker_file(dirfd, name, flags, where)
        return refused if fd is None else _ok(fd)
    fd, refused = _open_for_write(dirfd, name, flags, mode, where)
    if fd is None:
        if refused.reason in (LINK, NOT_REGULAR):
            report('write', where or name, refused.reason)
        return refused
    return _ok(fd)


def _tmp_name(name):
    return f'.{name}.tmp.{os.getpid()}.{secrets.token_hex(4)}'


def _closed_mode(mode):
    """`mode` without group or world write and without any execute bit: the
    mode of a file control puts where a worker can reach it."""
    return (mode & 0o644) | 0o600


def _is_controls(fd):
    """Whether the open file belongs to this process's user and no other
    user can write it."""
    try:
        st = os.fstat(fd)
    except OSError:
        return False
    return (st.st_uid == os.geteuid()
            and not st.st_mode & (stat.S_IWGRP | stat.S_IWOTH))


def _write_tmp(dirfd, name, data, mode):
    """Write `data` to a new temporary file beside `name`. (tmp name, None)
    or (None, Result). In a two-user deployment the mode is set explicitly,
    whatever the umask, with no group or world write, and the new file's
    owner is checked before a byte is written. It is made with 0600: a file
    another user could open before the `fchmod` would stay open for them
    after it."""
    tmp = _tmp_name(name)
    flags = (os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
             | os.O_CLOEXEC)
    try:
        fd = os.open(tmp, flags, mode if _ZONES is None else 0o600,
                     dir_fd=dirfd)
    except OSError as exc:
        return None, _no(_reason(exc))
    try:
        if _ZONES is not None:
            os.fchmod(fd, _closed_mode(mode))
            if not _is_controls(fd):
                os.close(fd)
                _unlink_quiet(dirfd, tmp)
                report('write', name, BAD_OWNER)
                return None, _no(BAD_OWNER)
        _write_all(fd, _to_bytes(data))
    except OSError:
        os.close(fd)
        _unlink_quiet(dirfd, tmp)
        return None, _no(ERROR)
    os.close(fd)
    return tmp, None


def _unlink_quiet(dirfd, name):
    try:
        os.unlink(name, dir_fd=dirfd)
    except OSError:
        pass


# ── A name a worker took first (two-user-split P4) ─────────────────────────
#
# In a two-user deployment a worker can make any name in a shared folder
# that control has not used yet. A link, a FIFO or a file there is replaced
# by control's own file. A folder is not: nothing can be renamed over it.
# Control owns the shared folders, so it moves such an entry to a generated
# name in the same folder (by descriptor, never following a link) and then
# takes the name. The moved entries are removed when the folder is next
# prepared (`sweep_aside`). Never in a folder another user owns, and never
# with no deployment file.

ASIDE_PREFIX = '.aside.'
#: How often a name is moved aside before the write gives up.
ASIDE_TRIES = 3
#: `Result.reason` when the name could not be taken after those tries.
PLANTED = 'planted'
_ASIDE_ENTRIES = 4096    # entries one sweep removes at most
_ASIDE_DEPTH = 16        # folders below a moved entry one sweep goes into


def _own_folder(dirfd):
    try:
        return os.fstat(dirfd).st_uid == os.geteuid()
    except OSError:
        return False


def set_aside(dirfd, name):
    """Move whatever is at `name` to a generated name in the same folder.
    Two-user deployment only, and only in a folder this process's user
    owns; otherwise a refusal and nothing is touched. Absent is `ok`."""
    if not _name_ok(name):
        return _no(BAD_NAME)
    if _ZONES is None or not _own_folder(dirfd):
        return _no(NOT_REGULAR)
    aside = f'{ASIDE_PREFIX}{secrets.token_hex(6)}.{name[:96]}'
    try:
        os.rename(name, aside, src_dir_fd=dirfd, dst_dir_fd=dirfd)
    except FileNotFoundError:
        return _ok()
    except OSError:
        return _no(ERROR)
    _say(('aside', name), f'fleetd: {name}: an entry another user made at '
                          f'this name was moved to {aside}')
    return _ok(aside)


def _remove_entry(dirfd, name, budget, depth):
    try:
        st = os.lstat(name, dir_fd=dirfd)
    except OSError:
        return
    if not stat.S_ISDIR(st.st_mode):
        _unlink_quiet(dirfd, name)
        return
    if depth > 0:
        try:
            fd = os.open(name, _DIR_FLAGS | os.O_NOFOLLOW, dir_fd=dirfd)
        except OSError:
            fd = None
        if fd is not None:
            try:
                for child in os.listdir(fd):
                    if budget[0] <= 0:
                        break
                    budget[0] -= 1
                    _remove_entry(fd, child, budget, depth - 1)
            except OSError:
                pass
            finally:
                os.close(fd)
    try:
        os.rmdir(name, dir_fd=dirfd)
    except OSError:
        pass


def sweep_aside(dirfd):
    """Remove the entries `set_aside` left in this folder: each by
    descriptor, no link followed, a bounded number per call. What cannot be
    removed (a folder control cannot open) stays under its generated name.
    Two-user deployment only, in a folder this process's user owns."""
    if _ZONES is None or not _own_folder(dirfd):
        return
    try:
        names = [n for n in os.listdir(dirfd) if n.startswith(ASIDE_PREFIX)]
    except OSError:
        return
    budget = [_ASIDE_ENTRIES]
    for name in names:
        if budget[0] <= 0:
            break
        budget[0] -= 1
        _remove_entry(dirfd, name, budget, _ASIDE_DEPTH)


# ── A folder only control writes (control-enforcement E3) ───────────────────
#
# The copy of the approved plan: made whole under a generated name, then
# renamed, so the name never leads to half a folder. Control owns the folder
# it is in and everything below it.

#: Control writes; the folder's group, the workspace group in a two-user
#: deployment, reads. The setgid bit gives each file below the same group.
TREE_DIR_MODE = 0o2750
TREE_FILE_MODE = 0o640


def remove_tree(dirfd, name):
    """Free `name`, a folder with all that is in it included. What cannot be
    removed stays under a generated name. Absent is `ok`. Only in a folder
    this process's user owns."""
    if not _name_ok(name):
        return _no(BAD_NAME)
    if not _own_folder(dirfd):
        return _no(BAD_OWNER)
    aside = f'{ASIDE_PREFIX}{secrets.token_hex(6)}.{name[:96]}'
    try:
        os.rename(name, aside, src_dir_fd=dirfd, dst_dir_fd=dirfd)
    except FileNotFoundError:
        return _ok()
    except OSError as exc:
        return _no(_reason(exc))
    _remove_entry(dirfd, aside, [_ASIDE_ENTRIES], _ASIDE_DEPTH)
    return _ok()


def _tree_dir(parent, name):
    """A descriptor of the new folder `name` in `parent`."""
    os.mkdir(name, 0o700, dir_fd=parent)
    return os.open(name, _DIR_FLAGS | os.O_NOFOLLOW, dir_fd=parent)


def _tree_file(parent, name, data, gid):
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                 | os.O_CLOEXEC, 0o600, dir_fd=parent)
    try:
        _write_all(fd, data)
        os.fchmod(fd, TREE_FILE_MODE)
        _tree_owned(fd, gid)
    finally:
        os.close(fd)


def _tree_owned(fd, gid):
    """Raise unless control owns the open entry and it has the group the
    worker reads it by (`gid` None: no group is named, one user)."""
    st = os.fstat(fd)
    if st.st_uid != os.geteuid() or gid not in (None, st.st_gid):
        raise _Refused(BAD_OWNER)


def place_tree(dirfd, name, files):
    """Put a folder `name` with `files` ({'a/b.md': bytes}) into the folder
    `dirfd`, which control owns, in place of whatever has the name. All of it
    or nothing: after a refusal there is no folder at the name."""
    paths = {path: path.split('/') for path in files}
    if not all(_name_ok(part) for parts in (*paths.values(), [name])
               for part in parts):
        return _no(BAD_NAME)
    freed = remove_tree(dirfd, name)
    if not freed.ok:
        return freed
    gid = _ZONES.workspace_gid if _ZONES is not None else None
    made = f'{ASIDE_PREFIX}{secrets.token_hex(6)}.{name[:96]}'
    dirs = {}
    try:
        dirs[()] = _tree_dir(dirfd, made)
        for path, parts in paths.items():
            for depth in range(1, len(parts)):
                above = tuple(parts[:depth])
                if above not in dirs:
                    dirs[above] = _tree_dir(dirs[above[:-1]], above[-1])
            _tree_file(dirs[tuple(parts[:-1])], parts[-1], files[path], gid)
        for fd in dirs.values():
            os.fchmod(fd, TREE_DIR_MODE)
            _tree_owned(fd, gid)
        os.rename(made, name, src_dir_fd=dirfd, dst_dir_fd=dirfd)
        # Another worker may have made the name in between: an empty folder
        # is replaced by the rename, anything else is an error above.
        there = os.lstat(name, dir_fd=dirfd)
        mine = os.fstat(dirs[()])
        if (there.st_dev, there.st_ino) != (mine.st_dev, mine.st_ino):
            raise _Refused(PLANTED)
        return _ok()
    except OSError as exc:
        _remove_entry(dirfd, made, [_ASIDE_ENTRIES], _ASIDE_DEPTH)
        reason = _reason(exc)
        report('copy', name, reason)
        return _no(reason)
    finally:
        for fd in dirs.values():
            os.close(fd)


def write_atomic(dirfd, name, data, mode=0o644, where=None):
    """Replace `name` with `data`: a temporary file made with `O_EXCL |
    O_NOFOLLOW` in the same directory, then `renameat`. A link at `name` is
    replaced by the new file, never written through. In a two-user
    deployment a folder at `name`, in a folder control owns, is moved aside
    first (`set_aside`); when the name still cannot be taken the reason is
    `planted`."""
    if not _name_ok(name):
        return _no(BAD_NAME)
    tmp, refused = _write_tmp(dirfd, name, data, mode)
    if tmp is None:
        return refused
    tries = 0
    while True:
        try:
            os.rename(tmp, name, src_dir_fd=dirfd, dst_dir_fd=dirfd)
            return _ok()
        except OSError as exc:
            reason = NOT_REGULAR if exc.errno in (
                errno.EISDIR, errno.ENOTEMPTY, errno.EEXIST) else ERROR
        if (reason == NOT_REGULAR and tries < ASIDE_TRIES
                and set_aside(dirfd, name).ok):
            tries += 1
            continue
        _unlink_quiet(dirfd, tmp)
        if reason == NOT_REGULAR:
            if tries:
                reason = PLANTED
            report('write', where or name, reason)
        return _no(reason)


def create_new(dirfd, name, data, mode=0o666):
    """Create `name` with `data` only when nothing is there: never replaces
    and never follows a link. The content appears whole (a temporary file,
    then a hard link; an exclusive create where links are not supported).
    `Result.ok` is False with reason `exists` when the name is taken.
    """
    if not _name_ok(name):
        return _no(BAD_NAME)
    tmp, refused = _write_tmp(dirfd, name, data, mode)
    if tmp is None:
        return refused
    try:
        os.link(tmp, name, src_dir_fd=dirfd, dst_dir_fd=dirfd,
                follow_symlinks=False)
        return _ok()
    except FileExistsError:
        return _no('exists')
    except OSError:
        if _ZONES is not None:
            # Two-user deployment: only the checked temporary file may take
            # the name. No fallback.
            return _no(ERROR)
        # No hard links on this filesystem: exclusive create.
        flags = (os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
                 | os.O_CLOEXEC)
        try:
            fd = os.open(name, flags, mode, dir_fd=dirfd)
        except FileExistsError:
            return _no('exists')
        except OSError as exc:
            return _no(_reason(exc))
        try:
            _write_all(fd, _to_bytes(data))
            return _ok()
        except OSError:
            return _no(ERROR)
        finally:
            os.close(fd)
    finally:
        _unlink_quiet(dirfd, tmp)


def remove(dirfd, name):
    """Remove the name (never what a link points at). Absent is `ok`."""
    if not _name_ok(name):
        return _no(BAD_NAME)
    try:
        os.unlink(name, dir_fd=dirfd)
    except FileNotFoundError:
        return _ok()
    except OSError as exc:
        # A folder at the name. In a two-user deployment, in a folder
        # control owns, it is moved aside: the name is then free, which is
        # what the caller asked for. Elsewhere it is a refusal, as before.
        if exc.errno in (errno.EISDIR, errno.EPERM) and _ZONES is not None:
            moved = False
            for _ in range(ASIDE_TRIES):
                if not set_aside(dirfd, name).ok:
                    break
                moved = True
                try:
                    os.lstat(name, dir_fd=dirfd)
                except FileNotFoundError:
                    return _ok()
                except OSError:
                    break
            if moved:
                return _no(PLANTED)
        return _no(_reason(exc))
    return _ok()


def append_line_path(path, text, mode=0o666):
    zones = _zones_for(path)
    return _with_parent(
        path, lambda d, n: append_line(
            d, n, text, mode, where=path, zone=zones is not None,
            control_log=zones is not None and zones.configured(path)))


def append_control_file_path(path, text, mode=0o640):
    return _with_parent(
        path, lambda d, n: append_control_file(d, n, text, mode, where=path))


def open_lock_path(path, mode=0o644):
    return _with_parent(
        path, lambda d, n: open_lock(d, n, mode, where=path,
                                     zone=_in_zone(path)))


def write_atomic_path(path, data, mode=0o644):
    return _with_parent(
        path, lambda d, n: write_atomic(d, n, data, mode, where=path))


def create_new_path(path, data, mode=0o666):
    return _with_parent(path, lambda d, n: create_new(d, n, data, mode))


def remove_path(path):
    return _with_parent(path, remove)


# ── What control's scripts share with a worker (two-user-split, slice P3b) ──
#
# A script that control runs makes the pipeline log, the outbox, a lock or
# `.ticket-auto/locks` when it is the first to need it, and the worker then
# writes there too. Such a file is control's, in the workspace group and
# writable by it (`_control_log_reason`); such a folder is too, with the
# setgid bit, so what is made in it has the group. Only below a configured
# zone root, never in the control directory, and only with a group from the
# deployment file. Used by `zone_io.py`; nothing here runs with no
# deployment file.

SHARED_FILE_MODE = 0o660
SHARED_DIR_MODE = 0o2775


def _sharing(path, dirfd):
    """The zones when control may make something shared at `path`, whose
    folder is open as `dirfd`; else None."""
    zones = _ZONES
    if (zones is None or zones.workspace_gid is None
            or zones.control_uid != os.geteuid()
            or not zones.configured(path) or zones.in_control(dirfd)):
        return None
    return zones


def _make_shared(dirfd, name, zones):
    """Create the shared file `name`. (fd, None) or (None, Result); a name
    that is taken, by a link too, is `exists`. It is made with its final
    mode (zone_io.py sets a umask that lets it), so a process that stops
    here leaves no file the other user cannot open; the mode is set again
    for a caller with another umask."""
    flags = (os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_EXCL
             | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        fd = os.open(name, flags, SHARED_FILE_MODE, dir_fd=dirfd)
    except FileExistsError:
        return None, _no('exists')
    except OSError as exc:
        return None, _no(_reason(exc))
    try:
        if os.fstat(fd).st_uid != zones.control_uid:
            raise OSError(errno.EPERM, 'owner')
        os.fchown(fd, -1, zones.workspace_gid)
        os.fchmod(fd, SHARED_FILE_MODE)
        return fd, None
    except OSError:
        # A file left with the wrong group would refuse every later append.
        _unlink_quiet(dirfd, name)
        os.close(fd)
        return None, _no(ERROR)


def _settled(dirfd, name, zones):
    """Wait a moment for a shared file another control process is making
    right now (control's, empty, its mode or group not yet the shared
    one)."""
    for _ in range(20):
        try:
            st = os.stat(name, dir_fd=dirfd, follow_symlinks=False)
        except OSError:
            return
        if not (stat.S_ISREG(st.st_mode) and st.st_uid == zones.control_uid
                and st.st_size == 0
                and (stat.S_IMODE(st.st_mode) != SHARED_FILE_MODE
                     or st.st_gid != zones.workspace_gid)):
            return
        time.sleep(0.01)


def _open_shared(dirfd, name, path):
    """A descriptor to append to or lock a file both users write: the
    worker's own, the shared one, or a new shared one."""
    zones = _sharing(path, dirfd)
    if zones is not None:
        fd, refused = _make_shared(dirfd, name, zones)
        if fd is not None:
            return fd, None
        if refused.reason != 'exists':
            report('write', path, refused.reason)
            return None, refused
        _settled(dirfd, name, zones)
    return _open_worker_file(dirfd, name, _APPEND_FLAGS, path,
                             control_log=zones is not None)


def open_shared_path(path):
    """`data`: a descriptor (write, append) of a file control and the worker
    both write, made when it is absent. The caller closes it. Outside a
    worker zone it is `open_lock`'s plain rule."""
    if _zones_for(path) is None:
        return open_lock_path(path)

    def call(dirfd, name):
        if not _name_ok(name):
            return _no(BAD_NAME)
        fd, refused = _open_shared(dirfd, name, path)
        return refused if fd is None else _ok(fd)
    return _with_parent(path, call)


def append_shared_path(path, text):
    """`append_line_path`, but the file is made, shared, when it is absent."""
    if _zones_for(path) is None:
        return append_line_path(path, text)
    opened = open_shared_path(path)
    return _append_all(opened.data, text) if opened.ok else opened


def open_read_path(path):
    """`data`: a descriptor for reading the regular file at `path`, with the
    reader's refusals. The caller closes it."""
    def call(dirfd, name):
        fd, refused = _open_regular(dirfd, name)
        return refused if fd is None else _ok(fd)
    return _with_parent_read(path, call)


#: The exchange root and a ticket's folder in it, in a two-user deployment
#: (slice P4): the whole mode, set-group-id and sticky bit included.
EXCHANGE_ROOT_MODE = 0o711
TICKET_DIR_MODE = 0o3770
#: `Result.reason` when the deployment file names no workspace group.
NO_GROUP = 'no-workspace-gid'


def ticket_folder_shapes():
    """(root shape, ticket folder shape) in a two-user deployment, None
    with no deployment file, or the reason (a str) when the deployment
    file names no workspace group."""
    ids = zone_ids()
    if ids is None:
        return None
    if ids.workspace_gid is None:
        return NO_GROUP
    return (Shape(ids.control_uid, ids.workspace_gid, EXCHANGE_ROOT_MODE),
            Shape(ids.control_uid, ids.workspace_gid, TICKET_DIR_MODE))


def open_ticket_folder(root_path, tid, create):
    """Result whose data is a descriptor of `<root_path>/<tid>`, a ticket's
    folder in the exchange root. The caller closes it.

    The one place that makes this folder, for fleetd (`exchange.py`) and
    for a control-run script (`make_shared_dir_path`, behind `wz_mkdir`).
    In a two-user deployment the root must have its shape (control,
    workspace group, 0711) and the folder gets or must have its own
    (control, workspace group, 3770); with no deployment file both are
    opened as before."""
    named = ticket_folder_shapes()
    if isinstance(named, str):
        return _no(named)
    root_shape, ticket_shape = named or (None, None)
    root = open_root(root_path, shape=root_shape)
    if not root.ok:
        return root
    try:
        return open_child(root.data, tid, create=create, shape=ticket_shape)
    finally:
        try:
            os.close(root.data)
        except OSError:
            pass


def _ticket_folder_first(zones, parts, path):
    """For `make_shared_dir_path`: when `path` is a ticket's folder in the
    exchange root, or below one, that folder is made by `open_ticket_folder`
    (3770), never as a shared folder (2775). Returns None to go on with the
    folders below it, else the Result to return."""
    root = zones.exchange
    if root is None or parts[:len(root)] != root:
        return None
    if len(parts) == len(root):
        return _ok() if os.path.isdir('/' + '/'.join(root)) else _no(ERROR)
    opened = open_ticket_folder('/' + '/'.join(root), parts[len(root)],
                                create=zones.control_uid == os.geteuid())
    if not opened.ok:
        report('mkdir', path, opened.reason)
        return opened
    os.close(opened.data)
    return _ok() if len(parts) == len(root) + 1 else None


def make_shared_dir_path(path):
    """The folder `path` and the missing ones above it, below a configured
    zone root, each shared. One that is there is left as it is, but it must
    be a folder that a write may land in. A ticket's folder in the exchange
    root is the exception: `open_ticket_folder` makes it, with its own
    shape."""
    zones = _ZONES
    if zones is None or _zones_for(path) is None:
        try:
            os.makedirs(_judged(os.fspath(path)), exist_ok=True)
            return _ok()
        except OSError as exc:
            return _no(_reason(exc))
    parts = _parts(path)
    first = _ticket_folder_first(zones, parts, path)
    if first is not None:
        return first
    missing = []
    fd = None
    try:
        while True:
            try:
                fd = zones.open_dir('/' + '/'.join(parts), write=True)
                break
            except OSError as exc:
                if (exc.errno != errno.ENOENT or not parts
                        or not zones.configured('/' + '/'.join(parts))):
                    raise
            missing.insert(0, parts[-1])
            parts = parts[:-1]
        for name in missing:
            parts = parts + (name,)
            here = '/' + '/'.join(parts)
            if _sharing(here, fd) is None:
                raise _Refused(BAD_OWNER)
            made = True
            try:
                os.mkdir(name, 0o700, dir_fd=fd)
            except FileExistsError:
                made = False
            below = _open_component(fd, name, _DIR_FLAGS | os.O_NOFOLLOW)
            os.close(fd)
            fd = below
            if made:
                # The folder just opened, not its name: a worker may have
                # moved another one there in between.
                st = os.fstat(fd)
                if (st.st_uid != zones.control_uid or st.st_mode & 0o077
                        or os.listdir(fd)):
                    raise _Refused(BAD_OWNER)
                os.fchown(fd, -1, zones.workspace_gid)
                os.fchmod(fd, SHARED_DIR_MODE)
        return _ok()
    except OSError as exc:
        reason = _reason(exc)
        report('mkdir', path, reason)
        return _no(reason)
    finally:
        if fd is not None:
            os.close(fd)
