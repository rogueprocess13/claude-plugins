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
    write_atomic(dirfd, name, data, mode)     temporary name, then rename
    create_new(dirfd, name, data, mode)       write-once, never replaces
    open_lock(dirfd, name)                    a lock file's descriptor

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
is not reported.

Each function also has a `*_path` form that takes a path, opens the parent
directory and calls the descriptor form. The parent directory is opened as
it is named: a log directory that is itself a symbolic link works as before.

Directory descriptors: `open_root(path)` opens a root with `O_DIRECTORY |
O_NOFOLLOW` and checks its owner and mode; `open_child(root_fd, name)` opens
a per-ticket directory under it without following a link.

**Not a protection yet.** fleetd and its workers are one Linux user. A
worker can still replace a parent directory, write the same lines fleetd
writes, or change a file between two reads. What this module removes is the
case where a planted link or FIFO makes fleetd write into, read from or
block on a file outside the directory it meant.

Stdlib only.
"""

import errno
import io
import json
import os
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
HARD_LINK = 'hard-link'        # more than one link: a warning, never a refusal
OVERSIZE = 'oversize'          # a one-shot file over its limit
MALFORMED = 'malformed'        # JSON that does not parse
WRONG_TYPE = 'wrong-type'      # JSON whose top level is not the kind asked
NOT_DIRECTORY = 'not-directory'
BAD_OWNER = 'bad-owner'        # a root another user owns
BAD_MODE = 'bad-mode'          # a root other users can write
BAD_NAME = 'bad-name'          # a name with a slash, or `.`/`..`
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


def _reason(exc):
    """The reason code for an OSError from an open."""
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


def open_root(path, owner_uid=None, private=False):
    """Open a root directory. `data` is the descriptor; the caller closes it.

    `O_DIRECTORY | O_NOFOLLOW`: a root that is a symbolic link is refused.
    Its owner must be the caller's user (or `owner_uid`), and other users
    must not be able to write it unless the sticky bit is set. With
    `private=True` (the control root) neither group nor other may write it,
    sticky bit or not. Group write is otherwise allowed: a two-user layout
    shares the exchange root through a group.
    """
    try:
        fd = os.open(os.fspath(path), _DIR_FLAGS | os.O_NOFOLLOW)
    except OSError as exc:
        return _no(_dir_reason(exc, os.fspath(path), None))
    try:
        st = os.fstat(fd)
        allowed = {os.geteuid()}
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


def open_child(root_fd, name, create=False, mode=0o700):
    """Open the directory `name` under `root_fd` without following a link.

    With `create`, the directory is made first when it is absent. `data` is
    the descriptor; the caller closes it.
    """
    if not _name_ok(name):
        return _no(BAD_NAME)
    if create:
        try:
            os.mkdir(name, mode, dir_fd=root_fd)
        except FileExistsError:
            pass
        except OSError as exc:
            return _no(_reason(exc))
    try:
        fd = os.open(name, _DIR_FLAGS | os.O_NOFOLLOW, dir_fd=root_fd)
    except OSError as exc:
        return _no(_dir_reason(exc, name, root_fd))
    return _ok(fd)


def _open_parent(path):
    """(descriptor of the parent directory, file name) for a path, or
    (None, Result) when the parent cannot be opened. The parent is opened
    as named, links in it followed: only the last name is guarded."""
    path = os.fspath(path)
    parent, name = os.path.split(path)
    if not _name_ok(name):
        return None, _no(BAD_NAME)
    try:
        return os.open(parent or '.', _DIR_FLAGS), name
    except OSError as exc:
        return None, _no(ABSENT if exc.errno == errno.ENOENT
                         else _reason(exc))
    except ValueError:
        return None, _no(BAD_NAME)


def _with_parent(path, call):
    dirfd, name = _open_parent(path)
    if dirfd is None:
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
        return os.open(parent or '.', _DIR_FLAGS), False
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
    fd = os.open(parent or '.', _DIR_FLAGS)
    kept[parent] = (fd, now)
    return fd, True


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


def read_json(dirfd, name, limit=None, kind=dict, where=None):
    """The file parsed as JSON. Refused when it does not parse (`malformed`)
    or its top level is not a `kind` (`wrong-type`). `kind=None` accepts
    any top level."""
    result = read_one_shot(dirfd, name, limit, where)
    if not result.ok:
        return result
    try:
        data = json.loads(result.data.decode('utf-8'))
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
# A path leaves the table at its next good read, or when it is gone.
_unreadable = {}
_UNREADABLE_MAX = 512


def _note(path, reason):
    try:
        key = os.fspath(path)
    except TypeError:
        return
    if not isinstance(key, str):
        return
    if reason in ('', ABSENT):
        _unreadable.pop(key, None)
        return
    if key in _unreadable or len(_unreadable) < _UNREADABLE_MAX:
        _unreadable[key] = reason


def unreadable():
    """{path: reason} for every log a reader of this module refused and has
    not read since. A missing file is never in it."""
    return dict(_unreadable)


def forget_unreadable(path):
    _unreadable.pop(str(path), None)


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
    turns CR LF and CR into LF, '' keeps them.
    """

    def __init__(self, path, limit=None, newline=None, what='log read',
                 errors='replace'):
        self.path = path
        self.reason = ''
        self._text = None
        self._raw = None
        self._what = what
        self._errors = errors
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
                  errors='replace'):
    """The whole log as text: what `Path.read_text()` gave for honest
    input. Refused over the limit; the text is held in memory, so use
    `LogLines` for a count or a sum. `errors='strict'` gives `malformed`
    (no hold, no note) for bytes that are not UTF-8."""
    log = LogLines(path, limit, newline, what, errors=errors)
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


def _probe_name(dirfd, name, limit):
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
                              else _probe_name(dirfd, name, limit))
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


def _open_for_write(dirfd, name, flags, mode, where=None):
    """Open a regular file for writing. (fd, None) or (None, Result). A
    second hard link is one warning line, not a refusal."""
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
    if st.st_nlink > 1:
        warn_hard_link('the write', where or name)
    return fd, None


def append_line(dirfd, name, text, mode=0o666, where=None):
    """Append `text` to `name` with one `O_APPEND` write.

    The file is created when absent, with `mode` under the process umask,
    as a plain `open(path, 'a')` creates it. `text` is written as given: the
    caller supplies the newline. A refused target (`link`, `not-regular`)
    is reported once on stderr; a missing directory is not, because that
    was silent before.
    """
    fd, refused = _open_for_write(dirfd, name, _APPEND_FLAGS, mode, where)
    if fd is None:
        if refused.reason in (LINK, NOT_REGULAR):
            report('write', where or name, refused.reason)
        return refused
    try:
        _write_all(fd, _to_bytes(text))
        return _ok()
    except OSError:
        return _no(ERROR)
    finally:
        os.close(fd)


def open_lock(dirfd, name, mode=0o644, where=None):
    """Open (creating when absent) a lock file. `data` is the descriptor,
    for `fcntl.flock`; the caller closes it. Never follows a link."""
    flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK | (
        os.O_CLOEXEC)
    fd, refused = _open_for_write(dirfd, name, flags, mode, where)
    if fd is None:
        if refused.reason in (LINK, NOT_REGULAR):
            report('write', where or name, refused.reason)
        return refused
    return _ok(fd)


def _tmp_name(name):
    return f'.{name}.tmp.{os.getpid()}.{secrets.token_hex(4)}'


def _write_tmp(dirfd, name, data, mode):
    """Write `data` to a new temporary file beside `name`. (tmp name, None)
    or (None, Result)."""
    tmp = _tmp_name(name)
    flags = (os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW
             | os.O_CLOEXEC)
    try:
        fd = os.open(tmp, flags, mode, dir_fd=dirfd)
    except OSError as exc:
        return None, _no(_reason(exc))
    try:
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


def write_atomic(dirfd, name, data, mode=0o644, where=None):
    """Replace `name` with `data`: a temporary file made with `O_EXCL |
    O_NOFOLLOW` in the same directory, then `renameat`. A link at `name` is
    replaced by the new file, never written through."""
    if not _name_ok(name):
        return _no(BAD_NAME)
    tmp, refused = _write_tmp(dirfd, name, data, mode)
    if tmp is None:
        return refused
    try:
        os.rename(tmp, name, src_dir_fd=dirfd, dst_dir_fd=dirfd)
    except OSError as exc:
        _unlink_quiet(dirfd, tmp)
        reason = NOT_REGULAR if exc.errno in (
            errno.EISDIR, errno.ENOTEMPTY, errno.EEXIST) else ERROR
        if reason == NOT_REGULAR:
            report('write', where or name, reason)
        return _no(reason)
    return _ok()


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
        return _no(_reason(exc))
    return _ok()


def append_line_path(path, text, mode=0o666):
    return _with_parent(
        path, lambda d, n: append_line(d, n, text, mode, where=path))


def open_lock_path(path, mode=0o644):
    return _with_parent(path, lambda d, n: open_lock(d, n, mode, where=path))


def write_atomic_path(path, data, mode=0o644):
    return _with_parent(
        path, lambda d, n: write_atomic(d, n, data, mode, where=path))


def create_new_path(path, data, mode=0o666):
    return _with_parent(path, lambda d, n: create_new(d, n, data, mode))


def remove_path(path):
    return _with_parent(path, remove)

