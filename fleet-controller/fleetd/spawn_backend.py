"""The one place where fleetd starts, signals, checks and reaps a process.

fleetd handles two kinds of process: a `worker` (a ticket's agent) and a
`sidecar` (fleetd's own telemetry exporter and observer). Every start, signal,
liveness check and reap of either goes through a backend defined here, so a
later backend (a root-owned spawner that runs the worker as another user) can
be added with no change to a call site.

This is structure, not a security boundary. While fleetd and its workers are
one Linux user, a worker can read fleetd's environment and state directly.

Pure stdlib. This module must not import `fleetd.supervisor`.
"""
import errno
import os
import sys
import threading
from collections import namedtuple

KIND_WORKER = 'worker'
KIND_SIDECAR = 'sidecar'
KINDS = (KIND_WORKER, KIND_SIDECAR)

# The only names a backend adds to a process's environment. A process id is
# not known before the fork, and the party that forks is the only one that
# knows it. `start` removes both names from `LaunchSpec.env` first, so an
# inherited or forged copy never survives.
BACKEND_INJECTED = ('FLEET_WORKER_PID', 'FLEET_WORKER_START_TICKS')


class LaunchSpec(namedtuple(
        'LaunchSpec',
        'kind argv env stdout_fd stderr_fd cwd new_session capture '
        'identity')):
    """What to start.

    kind:        'worker' or 'sidecar'.
    argv:        the command line; argv[0] is looked up on the env's PATH.
    env:         the whole environment of the process, less BACKEND_INJECTED.
    stdout_fd / stderr_fd: descriptors the caller opened, or None to keep the
                 inherited stream. The backend only duplicates them; it opens
                 nothing by path.
    cwd:         working directory, or None to keep the caller's.
    new_session: make the process a session leader (no controlling terminal).
    capture:     the names of the two output files, (stdout, stderr), for a
                 backend with `remote_workers`, which opens them itself.
    identity:    what that backend records about the worker: ticket,
                 generation, phase and session_id.

    `LocalBackend` reads neither of the last two.
    """
    __slots__ = ()

    def __new__(cls, kind, argv, env, stdout_fd=None, stderr_fd=None,
                cwd=None, new_session=False, capture=None, identity=None):
        if kind not in KINDS:
            raise ValueError(f'unknown launch kind: {kind!r}')
        return super().__new__(cls, kind, list(argv), dict(env), stdout_fd,
                               stderr_fd, cwd, bool(new_session), capture,
                               identity)


class Handle(namedtuple('Handle', 'pid start_ticks kind child handle_id')):
    """A process a backend knows.

    start_ticks: the process start time (field 22 of /proc/<pid>/stat) as the
                 parent read it, or None when it could not be read.
    child:       True when this backend started the process in this fleetd
                 life; False for a process adopted from a record. In other
                 words: whether the backend can take its exit, so a worker
                 the spawner holds is always True.
    handle_id:   the spawner's id of the process, '' for every other.
    """
    __slots__ = ()

    def __new__(cls, pid, start_ticks=None, kind=KIND_WORKER, child=True,
                handle_id=''):
        return super().__new__(cls, int(pid), start_ticks, kind, bool(child),
                               handle_id)


class ExitInfo(namedtuple('ExitInfo', 'pid known exit_type exit_code')):
    """One exit. `known` is False for a process this fleetd did not start:
    its exit code cannot be read, only that it is gone."""
    __slots__ = ()

    def __new__(cls, pid, known=True, exit_type='unknown', exit_code=None):
        return super().__new__(cls, int(pid), bool(known), exit_type,
                               exit_code)


class SpawnBackend:
    """The interface. A backend implements every call that raises
    NotImplementedError here, but `held`."""

    #: True when workers run outside fleetd (the spawner): the backend opens
    #: the worker's output files and needs a `cwd`, and it answers `held`.
    remote_workers = False

    #: The folder of the workers' output files when the backend writes them,
    #: else None (the state directory, which fleetd writes).
    capture_dir = None

    def start(self, spec):
        """Start `spec`. Returns a Handle. Raises OSError when it cannot."""
        raise NotImplementedError

    def signal(self, handle, sig):
        """Send `sig` to the handle's whole group. True when sent."""
        raise NotImplementedError

    def alive(self, handle):
        """True while the handle's process exists and is the same process."""
        raise NotImplementedError

    def begin_pass(self):
        """A new supervisor cycle begins."""

    def poll(self):
        """Slow work before `collect()`; called with no lock held."""

    def collect(self):
        """Exits of processes this backend started. A list of ExitInfo."""
        raise NotImplementedError

    def handle_for(self, pid, start_ticks=None):
        """The Handle for `pid`: the backend's own when it started the
        process, else a handle for a process it did not start, carrying the
        start ticks the caller read from a record (or None)."""
        return Handle(pid, start_ticks, KIND_WORKER, False)

    def reap(self, handle):
        """True when the handle's process is known to be gone after an
        attempt to take its exit. Used between the rungs of a kill; the exit
        status is dropped, because the caller writes the kill's own record."""
        raise NotImplementedError

    def held(self):
        """Processes the backend still holds from an earlier fleetd life.

        Only a backend with `remote_workers` has an answer
        (`spawner_backend.SpawnerBackend`). With the local backend adoption
        after a restart goes through the run registry.
        """
        raise NotImplementedError

    def group_alive(self, pgid):
        """Whether a process of the group `pgid` lives. An unknown answer is
        True, the stricter one. Here: the module's own probe."""
        return group_alive(pgid)

    def signal_leaderless_group(self, pgid, sig):
        """Send `sig` to what is left of a worker's group after its leader
        (the process whose pid is `pgid`) is gone. True when sent.

        `signal(handle, sig)` cannot do this: it checks the leader first.
        Here: nothing is sent. A backend whose workers run elsewhere leaves
        the rest of a group to the process that started it."""
        return False


_backend = None


def get():
    """The process-wide backend. Created on first use."""
    global _backend
    if _backend is None:
        _backend = _default_backend()
    return _backend


def set_backend(backend):
    """Use `backend` from now on (fleetd's start, before any worker is
    looked at)."""
    global _backend
    _backend = backend


def set_for_test(backend):
    """Replace the backend. Returns the previous one (None when unset), so a
    test can put it back. Passing None restores the default on next `get()`."""
    global _backend
    previous = _backend
    _backend = backend
    return previous


def read_start_ticks(pid):
    """Field 22 of /proc/<pid>/stat (start time in clock ticks since boot).

    Returns an int, or None when the process is gone or /proc cannot be read.
    The comm field may hold spaces and parentheses, so parse after the last
    closing one.
    """
    try:
        with open(f'/proc/{pid}/stat') as f:
            stat = f.read()
    except OSError:
        return None
    close_paren = stat.rfind(')')
    if close_paren == -1:
        return None
    fields = stat[close_paren + 2:].split()
    try:
        return int(fields[19])
    except (ValueError, IndexError):
        return None


def _is_zombie(pid):
    try:
        with open(f'/proc/{pid}/stat') as f:
            stat = f.read()
    except OSError:
        return False
    fields = stat[stat.rfind(')') + 2:].split()
    return bool(fields) and fields[0] == 'Z'


def parse_start_ticks(value):
    """Start ticks from a record (a string, an int or nothing) as an int, or
    None when the record holds none."""
    try:
        ticks = int(str(value).strip())
    except (TypeError, ValueError):
        return None
    return ticks if ticks > 0 else None


def kill_group(pgid, sig):
    """Signal the process group `pgid`, for a helper process the caller
    started itself in its own session and still holds (a timeout kill).

    Not for workers: a worker is signalled through `signal(handle, sig)`,
    which checks the target first. Returns True when the signal was sent.
    """
    try:
        pgid = int(pgid)
    except (TypeError, ValueError):
        return False
    if pgid <= 1 or pgid == os.getpgrp():
        return False
    try:
        os.killpg(pgid, sig)
    except OSError:
        return False
    return True


def group_alive(pgid):
    """Whether a process of the process group `pgid` lives (signal 0; no
    signal is delivered). Used by the control-facts recorder's manifest
    path: a worker's group outliving its reap means a process of the
    worker may still write (control-recorded-facts slice 4b). An unknown
    answer is True, the stricter one: permission refused, any other OS
    error, and fleetd's own group (a worker that shares it is never seen
    gone; review of #1002)."""
    try:
        pgid = int(pgid)
    except (TypeError, ValueError):
        return False
    if pgid <= 1:
        return False
    if pgid == os.getpgrp():
        return True
    try:
        os.killpg(pgid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    return True


def alive_or_unknown(handle):
    """Whether the handle's process lives, for a process of another user.

    "Not permitted" means it is there: control may not signal a worker's
    process. Only "no such process", a zombie and a start time that differs
    from the handle's say it is gone.
    """
    if handle.pid <= 1:
        return False
    try:
        os.kill(handle.pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        pass
    if not handle.child and _is_zombie(handle.pid):
        return False
    if handle.start_ticks is None:
        return True
    now = read_start_ticks(handle.pid)
    return now is None or now == handle.start_ticks


def _exit_info(pid, status):
    if os.WIFEXITED(status):
        return ExitInfo(pid, True, 'exit', os.WEXITSTATUS(status))
    if os.WIFSIGNALED(status):
        return ExitInfo(pid, True, 'signal', -os.WTERMSIG(status))
    return ExitInfo(pid, True, 'unknown', status)


class LocalBackend(SpawnBackend):
    """Starts the process as a direct child of fleetd, as the same user."""

    def __init__(self):
        self._lock = threading.Lock()
        # pid -> Handle, every process this backend forked and has not yet
        # reaped. `collect` and `reap` remove an entry when they take the
        # exit.
        self._started = {}
        # Two-user deployment (fleetd/assurance.py): a worker must run as
        # the other user, which this backend cannot do. Sidecars still
        # start here, as control.
        self._refuse_workers = False

    def refuse_workers(self):
        """From now on refuse every `worker` start (a two-user deployment).
        One way: nothing turns it off in this fleetd life."""
        self._refuse_workers = True

    @property
    def starts_workers(self):
        """False once `refuse_workers` was called."""
        return not self._refuse_workers

    def start(self, spec):
        if self._refuse_workers and spec.kind == KIND_WORKER:
            raise OSError(errno.EPERM,
                          'two-user deployment: the local backend does not '
                          'start a worker (it would run as control)')
        # Never trust a copy of the identity pair that came with the spec.
        env = {k: str(v) for k, v in spec.env.items()
               if k not in BACKEND_INJECTED}
        pid = os.fork()
        if pid == 0:
            self._child(spec, env)  # does not return
        # exec keeps the pid and the start time, so the parent's read is the
        # child's own number and needs nothing from the child.
        handle = Handle(pid, read_start_ticks(pid), spec.kind, True)
        with self._lock:
            self._started[pid] = handle
        return handle

    def started(self):
        """Handles of the processes this backend forked and has not reaped
        (a copy)."""
        with self._lock:
            return list(self._started.values())

    def handle_for(self, pid, start_ticks=None):
        try:
            pid = int(pid)
        except (TypeError, ValueError):
            return Handle(0, None, KIND_WORKER, False)
        with self._lock:
            own = self._started.get(pid)
        if own is not None:
            return own
        return Handle(pid, parse_start_ticks(start_ticks), KIND_WORKER, False)

    @staticmethod
    def _same_process(handle):
        """False when the pid now names another process than the handle's.

        Only a handle that carries start ticks can be checked. An unreadable
        /proc entry is not proof of a reuse: the process may have just gone,
        and the signal call that follows then finds nothing.
        """
        if handle.start_ticks is None:
            return True
        now = read_start_ticks(handle.pid)
        return now is None or now == handle.start_ticks

    def signal(self, handle, sig):
        pid = handle.pid
        if pid <= 1 or pid == os.getpid():
            return False
        try:
            if os.getpgid(pid) == os.getpgrp():
                # fleetd's own group. A worker leads its own group; a pid in
                # ours is not one (or has not reached its own group yet).
                return False
        except ProcessLookupError:
            return False
        except OSError:
            pass
        if not self._same_process(handle):
            print(f'spawn_backend: pid {pid} is not the process that was '
                  f'started (start time differs); signal {int(sig)} not sent',
                  file=sys.stderr)
            return False
        try:
            os.killpg(pid, sig)
        except ProcessLookupError:
            return False  # already gone
        except PermissionError:
            print(f'spawn_backend: not permitted to signal group {pid}; '
                  f'signal {int(sig)} not sent', file=sys.stderr)
            return False
        return True

    def signal_leaderless_group(self, pgid, sig):
        """As the interface says. Sent only while no live process has the
        pid `pgid`: a pid is not given out again while a group still has
        it as its id, so the group is then the one the leader left behind.
        Never pid 1 and never fleetd's own group."""
        try:
            pgid = int(pgid)
        except (TypeError, ValueError):
            return False
        if pgid <= 1 or pgid == os.getpid() or pgid == os.getpgrp():
            return False
        try:
            os.kill(pgid, 0)
        except ProcessLookupError:
            pass
        except OSError:
            return False
        else:
            if not _is_zombie(pgid):
                return False
        try:
            os.killpg(pgid, sig)
        except OSError:
            return False  # nothing left, or not permitted
        return True

    def alive(self, handle):
        pid = handle.pid
        if pid <= 1:
            return False
        try:
            os.kill(pid, 0)
        except OSError:
            return False
        if not handle.child and _is_zombie(pid):
            # Exited, waiting for its own parent to take the exit. For a
            # process this fleetd cannot reap, that is gone.
            return False
        return self._same_process(handle)

    def collect(self):
        """Exits of the processes this backend forked, each taken with its
        own `waitpid(pid)`. Never `waitpid(-1)`: a helper that another thread
        started keeps its exit status for the code that waits for it."""
        out = []
        with self._lock:
            for pid in list(self._started):
                try:
                    wpid, status = os.waitpid(pid, os.WNOHANG)
                except ChildProcessError:
                    # Taken elsewhere (a kill's own reap). Nothing to report.
                    del self._started[pid]
                    continue
                if wpid != pid:
                    continue
                del self._started[pid]
                out.append(_exit_info(pid, status))
        return out

    def reap(self, handle):
        pid = handle.pid
        if pid <= 0:
            return True
        with self._lock:
            try:
                wpid, _status = os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                # Not a child of this process (adopted, or already reaped):
                # there is no exit to take.
                self._started.pop(pid, None)
                return True
            if wpid == pid:
                self._started.pop(pid, None)
                return True
        return False

    @staticmethod
    def _child(spec, env):
        """Runs in the forked child. Ends in exec or `_exit(127)`; it never
        returns into the caller's code."""
        try:
            # Own process group, so a kill can signal the whole subtree.
            # With `new_session` the process leads a new session as well: a
            # session leader leads its group, so the kill is the same, and
            # the process has no controlling terminal.
            in_new_session = False
            if spec.new_session:
                try:
                    os.setsid()
                    in_new_session = True
                except OSError:
                    pass  # falls back to the group below
            if not in_new_session:
                try:
                    os.setpgid(0, 0)
                except OSError:
                    pass  # best-effort: already the group leader

            # Detached stdin: the process must not compete for a terminal,
            # and a worker otherwise stalls for seconds waiting on stdin.
            # O_NOCTTY: a session leader must not gain a controlling terminal
            # from what it opens here.
            try:
                flags = os.O_RDONLY
                if spec.new_session:
                    flags |= os.O_NOCTTY
                fd = os.open(os.devnull, flags)
                os.dup2(fd, 0)
                os.close(fd)
            except OSError:
                pass

            # Only duplicate what the caller opened. A missing descriptor
            # keeps the inherited stream; it never stops the start.
            for given, target in ((spec.stdout_fd, 1), (spec.stderr_fd, 2)):
                if given is None:
                    continue
                try:
                    os.dup2(given, target)
                except OSError:
                    pass

            if spec.cwd:
                os.chdir(spec.cwd)

            env[BACKEND_INJECTED[0]] = str(os.getpid())
            ticks = read_start_ticks(os.getpid())
            if ticks is not None:
                env[BACKEND_INJECTED[1]] = str(ticks)

            os.execvpe(spec.argv[0], spec.argv, env)
        except BaseException:  # noqa: B902 - nothing may escape the child
            pass
        # exec failed. Exit so the parent's reaper records the failure, and
        # no forked interpreter goes on running the caller's code.
        os._exit(127)


def _default_backend():
    return LocalBackend()
