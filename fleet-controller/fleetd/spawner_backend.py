"""The spawn backend of a two-user deployment (two-user-split, slice P2).

Workers are started, signalled and waited for by the root-owned spawner,
over its socket (`spawner_client.py`, `docs/spawner-protocol.md`). Sidecars
(the telemetry exporter and the observer) are fleetd's own processes and
stay on a `LocalBackend`, which refuses every worker.

Rules:

- A worker is named by the spawner's handle, never by its pid. No call here
  signals a worker by pid, so a stop never reaches a process that took the
  pid over.
- When the spawner cannot be asked, a worker counts as alive.
- An exit is read, handed to the caller, and released on the next pass. A
  fleetd that stops in between finds it again in `held()`.

Structure, not a security boundary, until the split is on and the self-check
passes on the built image.

Stdlib only. Must not import `fleetd.supervisor`.
"""

import os
import shutil
import sys
import threading
import uuid
from collections import namedtuple

from fleetd import spawn_backend as _sb
from fleetd import spawner_client as _client

# How many passes a start that got no answer is looked for: the spawner may
# still be starting it when it answers again.
_DOUBTFUL_LOOKS = 20

_SIGNALS = {2: 'INT', 15: 'TERM', 9: 'KILL'}

#: One process the spawner holds: a worker that runs, or one whose exit
#: nobody has released yet.
Held = namedtuple('Held', 'handle_id ref kind ticket generation phase '
                          'session_id pid start_ticks started_at exited')


def _say(text):
    print(f'fleetd: spawner backend: {text}', file=sys.stderr)


class SpawnerBackend(_sb.SpawnBackend):
    """Workers through the spawner, sidecars through `local`."""

    remote_workers = True

    def __init__(self, socket_path, capture_dir, local=None, server_uid=0):
        self.socket_path = str(socket_path or '')
        self.capture_dir = str(capture_dir or '') or None
        self._server_uid = server_uid
        self._local = local if local is not None else _sb.LocalBackend()
        self._local.refuse_workers()
        #: True when the last call got no answer. The supervisor then runs
        #: the self-check at once instead of at its next turn.
        self.lost = False
        self._lock = threading.Lock()
        self._held = {}        # pid -> Handle, every worker not yet released
        self._reported = {}    # pid -> Handle whose exit the caller has
        self._doubtful = {}    # ref of a start with no answer -> looks left

    # ── the wire ──────────────────────────────────────────────────────────

    def _call(self, request, timeout=_client.TIMEOUT, **fields):
        try:
            reply = _client.call(
                self.socket_path, dict(fields, request=request),
                timeout=timeout, server_uid=self._server_uid)
        except _client.SpawnerError as exc:
            self.lost = exc.code == _client.UNREACHABLE
            raise
        self.lost = False
        return reply

    # ── start ─────────────────────────────────────────────────────────────

    @property
    def starts_workers(self):
        """True when the socket and the capture folder are known. Whether
        the spawner answers is `problem()`'s question."""
        return bool(self.socket_path and self.capture_dir)

    def start(self, spec):
        if spec.kind != _sb.KIND_WORKER:
            return self._local.start(spec)
        if not self.starts_workers:
            raise _client.SpawnerError(
                _client.UNREACHABLE, 'no socket path or capture folder')
        if not spec.cwd or not spec.capture or not spec.identity:
            raise _client.SpawnerError(
                'BAD_FIELD', 'a worker needs cwd, capture and identity')
        argv = list(spec.argv)
        if not os.path.isabs(argv[0]):
            # The spawner takes an absolute path only, and its list decides.
            argv[0] = shutil.which(argv[0]) or argv[0]
        ident = spec.identity
        fields = {
            'ref': uuid.uuid4().hex, 'kind': 'worker', 'argv': argv,
            'env': _client.request_env(spec.env), 'cwd': str(spec.cwd),
            'ticket': str(ident['ticket']),
            'generation': int(ident['generation']),
            'phase': str(ident.get('phase') or ''),
            'session_id': str(ident.get('session_id') or ''),
            'capture': {'stdout': spec.capture[0], 'stderr': spec.capture[1]},
        }
        try:
            reply = self._start_once(fields)
        except _client.SpawnerError as exc:
            if not exc.unknown:
                raise
            # The worker may run. The same `ref` again never starts a
            # second one.
            try:
                reply = self._start_once(fields)
            except _client.SpawnerError as again:
                if again.unknown or again.code == _client.UNREACHABLE:
                    with self._lock:
                        self._doubtful[fields['ref']] = _DOUBTFUL_LOOKS
                raise
        with self._lock:
            self._held[reply.pid] = reply
            self._reported.pop(reply.pid, None)
        return reply

    def _start_once(self, fields):
        reply = self._call('start', timeout=_client.START_TIMEOUT, **fields)
        return _sb.Handle(_client.field(reply, 'pid', int, 2),
                          _client.field(reply, 'start_ticks', int, 1),
                          _sb.KIND_WORKER, True,
                          _client.field(reply, 'handle', str))

    # ── handles ───────────────────────────────────────────────────────────

    def adopt(self, pid, start_ticks, handle_id):
        """Take over a worker an earlier fleetd started."""
        handle = _sb.Handle(pid, _sb.parse_start_ticks(start_ticks),
                            _sb.KIND_WORKER, True, str(handle_id))
        with self._lock:
            self._held[handle.pid] = handle
        return handle

    def forget(self, handle):
        """The caller has recorded this handle's exit already: release it on
        the next pass and report nothing."""
        with self._lock:
            self._held[handle.pid] = handle
            self._reported[handle.pid] = handle

    def holds(self, pid):
        """Whether `pid` is a worker the spawner holds, as far as this
        backend knows."""
        with self._lock:
            return pid in self._held

    def handle_for(self, pid, start_ticks=None):
        try:
            pid = int(pid)
        except (TypeError, ValueError):
            return _sb.Handle(0, None, _sb.KIND_WORKER, False)
        with self._lock:
            own = self._held.get(pid)
        if own is None:
            return self._local.handle_for(pid, start_ticks)
        ticks = _sb.parse_start_ticks(start_ticks)
        if (ticks is not None and own.start_ticks is not None
                and ticks != own.start_ticks):
            # The caller means an earlier process with this pid.
            return _sb.Handle(pid, ticks, _sb.KIND_WORKER, False)
        return own

    def _is_reported(self, handle):
        with self._lock:
            return self._reported.get(handle.pid) == handle

    def _drop(self, handle):
        with self._lock:
            for table in (self._held, self._reported):
                if table.get(handle.pid) == handle:
                    del table[handle.pid]

    # ── signal, liveness, exits ───────────────────────────────────────────

    def signal(self, handle, sig):
        if not handle.handle_id:
            if handle.kind == _sb.KIND_SIDECAR:
                return self._local.signal(handle, sig)
            # A worker with no handle is gone or was never the spawner's.
            # Its pid may be anyone's.
            _say(f'pid {handle.pid} has no handle; signal {int(sig)} not '
                 f'sent')
            return False
        if self._is_reported(handle):
            return False
        name = _SIGNALS.get(int(sig))
        if name is None:
            return False
        try:
            reply = self._call('signal', handle=handle.handle_id, signal=name)
            return _client.field(reply, 'sent', bool)
        except _client.SpawnerError as exc:
            _say(f'signal {name} for pid {handle.pid}: {exc.strerror}')
            return False

    def alive(self, handle):
        if not handle.handle_id:
            if handle.kind == _sb.KIND_SIDECAR:
                return self._local.alive(handle)
            return _sb.alive_or_unknown(handle)
        if self._is_reported(handle):
            return False
        try:
            return _client.field(
                self._call('alive', handle=handle.handle_id), 'alive', bool)
        except _client.SpawnerError as exc:
            return exc.code != 'NO_SUCH_HANDLE'

    def group_alive(self, pgid):
        try:
            pgid = int(pgid)
        except (TypeError, ValueError):
            return False
        if pgid <= 1:
            return False
        if any(h.pid == pgid for h in self._local.started()):
            return self._local.group_alive(pgid)
        try:
            return _client.field(
                self._call('alive', session=pgid), 'alive', bool)
        except _client.SpawnerError:
            return True

    def _exit_of(self, handle):
        """The handle's exit as an ExitInfo, or None while it runs. Raises
        SpawnerError when the spawner gives no answer."""
        try:
            reply = self._call('wait', handle=handle.handle_id)
        except _client.SpawnerError as exc:
            if exc.code == 'NO_SUCH_HANDLE':
                return _sb.ExitInfo(handle.pid, False)
            raise
        if _client.field(reply, 'state', str) != 'exited':
            return None
        kind = _client.field(reply, 'exit_type', str)
        code = _client.field(reply, 'exit_code', int, 0)
        if kind not in ('exit', 'signal'):
            raise _client.SpawnerError(_client.BAD_REPLY, 'exit_type')
        return _sb.ExitInfo(handle.pid, True, kind,
                            -code if kind == 'signal' else code)

    def collect(self):
        out = self._local.collect()
        try:
            self._release_reported()
            self._end_doubtful()
            with self._lock:
                todo = [h for pid, h in self._held.items()
                        if pid not in self._reported]
            for handle in todo:
                info = self._exit_of(handle)
                if info is None:
                    continue
                with self._lock:
                    self._reported[handle.pid] = handle
                out.append(info)
        except _client.SpawnerError as exc:
            # No answer is not an exit: every worker left counts as running.
            _say(f'exits not read: {exc.strerror}')
        return out

    def _release_reported(self):
        with self._lock:
            reported = list(self._reported.values())
        for handle in reported:
            try:
                reply = self._call('wait', handle=handle.handle_id,
                                   release=True)
                if _client.field(reply, 'state', str) != 'exited':
                    continue  # told to end, not gone yet: the next pass
            except _client.SpawnerError as exc:
                if exc.code != 'NO_SUCH_HANDLE':
                    raise
            self._drop(handle)

    def _end_doubtful(self):
        """End the workers of starts that were reported as failed because no
        answer came: nobody supervises them."""
        with self._lock:
            refs = set(self._doubtful)
        if not refs:
            return
        found = set()
        for held in self.held():
            if held.ref not in refs:
                continue
            found.add(held.ref)
            _say(f'pid {held.pid}: its start was reported as failed; ended')
            if not held.exited:
                self._call('signal', handle=held.handle_id, signal='KILL')
            self.forget(_sb.Handle(held.pid, held.start_ticks,
                                   _sb.KIND_WORKER, True, held.handle_id))
        with self._lock:
            for ref in refs:
                left = self._doubtful.get(ref, 0) - 1
                if ref in found or left <= 0:
                    self._doubtful.pop(ref, None)
                else:
                    self._doubtful[ref] = left

    def reap(self, handle):
        if not handle.handle_id:
            if handle.kind == _sb.KIND_SIDECAR:
                return self._local.reap(handle)
            return not _sb.alive_or_unknown(handle)
        if self._is_reported(handle):
            return True
        try:
            if self._exit_of(handle) is None:
                return False
        except _client.SpawnerError:
            return False
        with self._lock:
            self._reported[handle.pid] = handle
        return True

    def held(self):
        """Every worker the spawner holds, running or with an exit not yet
        released. Raises SpawnerError."""
        out = []
        for row in _client.field(self._call('held'), 'handles', list):
            if not isinstance(row, dict):
                raise _client.SpawnerError(_client.BAD_REPLY, 'handles')
            if row.get('kind') != 'worker':
                continue
            state = _client.field(row, 'state', str)
            out.append(Held(
                _client.field(row, 'handle', str),
                _client.field(row, 'ref', str), 'worker',
                _client.field(row, 'ticket', str),
                _client.field(row, 'generation', int, 0),
                _client.field(row, 'phase', str),
                _client.field(row, 'session_id', str),
                _client.field(row, 'pid', int, 2),
                _client.field(row, 'start_ticks', int, 1),
                _client.field(row, 'started_at', str), state == 'exited'))
        return out

    # ── captures, jobs, the self-check ────────────────────────────────────

    def capture_remove(self, name):
        """Remove one capture file. True when it is gone. Never raises."""
        if not _client.CAPTURE_NAME.match(name):
            return False
        try:
            self._call('capture-remove', name=name)
            return True
        except _client.SpawnerError as exc:
            _say(f'capture {name} not removed: {exc.strerror}')
            return False

    def job(self, argv, env, cwd, timeout_secs):
        """Run one listed program as the worker, to its end. Returns the
        reply (`docs/spawner-protocol.md`, `job`). Raises SpawnerError."""
        return self._call('job', timeout=timeout_secs + 10,
                          argv=list(argv), env=_client.request_env(env),
                          cwd=str(cwd), timeout_ms=int(timeout_secs * 1000))

    def problem(self, two_user, managed):
        """'' when the spawner answers and reads the deployment as fleetd
        does, else a fixed code."""
        if not self.socket_path:
            return 'NO_SPAWNER_SOCKET'
        if not self.capture_dir:
            return 'NO_CAPTURE_DIR'
        try:
            reply = self._call('mode')
            seen = (_client.field(reply, 'two_user', int),
                    _client.field(reply, 'managed', int))
        except _client.SpawnerError as exc:
            return exc.code
        if seen != (int(bool(two_user)), int(bool(managed))):
            return 'MODE_MISMATCH'
        return ''

    def probe(self):
        """'' when every probe item passed, else a fixed code that names the
        failed items. The failed rows go to stderr."""
        try:
            reply = self._call('probe', timeout=_client.PROBE_TIMEOUT)
            items = _client.field(reply, 'items', dict)
            rows = _client.field(reply, 'failed', list)
        except _client.SpawnerError as exc:
            return exc.code
        failed = [i for i in _client.PROBE_ITEMS if items.get(i) != 'ok']
        for row in rows[:20]:
            if isinstance(row, dict):
                text = ' '.join(str(row.get(k) or '-')[:200]
                                for k in ('item', 'path', 'errno'))
                _say('probe failed: ' + ''.join(
                    c if c.isprintable() else '?' for c in text))
        if failed:
            return 'PROBE_FAILED_' + '_'.join(failed)
        if reply.get('result') != 'ok' or rows:
            return 'PROBE_FAILED'
        return ''
