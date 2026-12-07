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
        'kind argv env stdout_fd stderr_fd cwd new_session')):
    """What to start.

    kind:        'worker' or 'sidecar'.
    argv:        the command line; argv[0] is looked up on the env's PATH.
    env:         the whole environment of the process, less BACKEND_INJECTED.
    stdout_fd / stderr_fd: descriptors the caller opened, or None to keep the
                 inherited stream. The backend only duplicates them; it opens
                 nothing by path.
    cwd:         working directory, or None to keep the caller's.
    new_session: make the process a session leader (no controlling terminal).
    """
    __slots__ = ()

    def __new__(cls, kind, argv, env, stdout_fd=None, stderr_fd=None,
                cwd=None, new_session=False):
        if kind not in KINDS:
            raise ValueError(f'unknown launch kind: {kind!r}')
        return super().__new__(cls, kind, list(argv), dict(env), stdout_fd,
                               stderr_fd, cwd, bool(new_session))


class Handle(namedtuple('Handle', 'pid start_ticks kind child')):
    """A process a backend knows.

    start_ticks: the process start time (field 22 of /proc/<pid>/stat) as the
                 parent read it, or None when it could not be read.
    child:       True when this backend started the process in this fleetd
                 life; False for a process adopted from a record.
    """
    __slots__ = ()

    def __new__(cls, pid, start_ticks=None, kind=KIND_WORKER, child=True):
        return super().__new__(cls, int(pid), start_ticks, kind, bool(child))


class ExitInfo(namedtuple('ExitInfo', 'pid known exit_type exit_code')):
    """One exit. `known` is False for a process this fleetd did not start:
    its exit code cannot be read, only that it is gone."""
    __slots__ = ()

    def __new__(cls, pid, known=True, exit_type='unknown', exit_code=None):
        return super().__new__(cls, int(pid), bool(known), exit_type,
                               exit_code)


class SpawnBackend:
    """The interface. A backend implements all five calls."""

    def start(self, spec):
        """Start `spec`. Returns a Handle. Raises OSError when it cannot."""
        raise NotImplementedError

    def signal(self, handle, sig):
        """Send `sig` to the handle's whole group. True when sent."""
        raise NotImplementedError

    def alive(self, handle):
        """True while the handle's process exists and is the same process."""
        raise NotImplementedError

    def collect(self):
        """Exits of processes this backend started. A list of ExitInfo."""
        raise NotImplementedError

    def held(self):
        """Processes the backend still holds from an earlier fleetd life.

        No backend implements this yet. Adoption after a restart goes through
        the run registry, as before.
        """
        raise NotImplementedError


_backend = None


def get():
    """The process-wide backend. Created on first use."""
    global _backend
    if _backend is None:
        _backend = _default_backend()
    return _backend


def set_for_test(backend):
    """Replace the backend. Returns the previous one (None when unset), so a
    test can put it back. Passing None restores the default on next `get()`."""
    global _backend
    previous = _backend
    _backend = backend
    return previous


def _default_backend():
    return SpawnBackend()
