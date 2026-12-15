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
- The calls to the spawner that take exits are in `poll()`, which the
  supervisor makes with no lock held; `collect()` hands over what it found.
- After one call with no answer every further call of the pass fails at
  once, so a spawner that hangs costs one timeout per cycle (`begin_pass`).

Structure, not a security boundary, until the split is on and the self-check
passes on the built image.

Stdlib only. Must not import `fleetd.supervisor`.
"""

import os
import shutil
import sys
import threading
import time
import uuid
from collections import namedtuple

from fleetd import spawn_backend as _sb
from fleetd import spawner_client as _client

# Seconds between two repeats of a start that got no answer, the last one for
# good. It is repeated until the spawner gives a definite reply.
_REPEAT_AFTER = (0, 30, 60, 120, 300)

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

    def __init__(self, socket_path, capture_dir, local=None, server_uid=0,
                 program_path=None):
        """`program_path`: where a worker program given by name is looked
        for, as a PATH text. None is fleetd's own PATH (no deployment
        file)."""
        self.socket_path = str(socket_path or '')
        self.capture_dir = str(capture_dir or '') or None
        self._server_uid = server_uid
        self._program_path = program_path
        self._local = local if local is not None else _sb.LocalBackend()
        self._local.refuse_workers()
        #: True when the last call got no answer. The supervisor then runs
        #: the self-check at once instead of at its next turn.
        self.lost = False
        self._lock = threading.Lock()
        self._held = {}        # pid -> Handle, every worker not yet released
        self._reported = {}    # pid -> Handle whose exit the caller has
        self._ready = []       # exits `poll` found, for `collect`
        self._doubtful = {}    # ref of a start with no answer -> its
        #                        request, the repeats made, when the next is
        self._ending = {}      # pid -> (Handle, ticket): nobody's worker
        self._unread = {}      # handle id -> (Handle, ticket or '', code):
        #                        workers the last `poll` got no use from

    # ── the wire ──────────────────────────────────────────────────────────

    def begin_pass(self):
        """A new supervisor cycle: the spawner is asked again."""
        self.lost = False

    def _call(self, request, timeout=None, again=False, **fields):
        if self.lost and not again:
            raise _client.SpawnerError(
                _client.UNREACHABLE, 'no answer earlier in this pass')
        try:
            reply = _client.call(
                self.socket_path, dict(fields, request=request),
                timeout=_client.TIMEOUT if timeout is None else timeout,
                server_uid=self._server_uid)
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
        ticket = str(spec.identity['ticket'])
        with self._lock:
            if (ticket in {t for _h, t in self._ending.values()}
                    or ticket in {d['fields']['ticket']
                                  for d in self._doubtful.values()}):
                raise _client.SpawnerError(_client.EARLIER_START_OPEN)
        argv = list(spec.argv)
        if not os.path.isabs(argv[0]):
            # The spawner takes an absolute path only, and its list decides.
            found = shutil.which(argv[0], path=self._program_path)
            if not found or not os.path.isabs(found):
                raise _client.SpawnerError(_client.PROGRAM_NOT_FOUND,
                                           argv[0][:200])
            argv[0] = found
        ident = spec.identity
        fields = {
            'ref': uuid.uuid4().hex, 'kind': 'worker', 'argv': argv,
            'env': _client.request_env(spec.env), 'cwd': str(spec.cwd),
            'ticket': ticket,
            'generation': int(ident['generation']),
            'phase': str(ident.get('phase') or ''),
            'session_id': str(ident.get('session_id') or ''),
            'capture': {'stdout': spec.capture[0], 'stderr': spec.capture[1]},
        }
        try:
            reply = self._start_once(fields)
        except _client.SpawnerError as exc:
            if not _client.may_have_run(exc):
                raise
            # The worker may run. The same `ref` again never starts a
            # second one. After a timeout it is not asked again here: that
            # would double the wait.
            try:
                if exc.timed_out:
                    raise
                reply = self._start_once(fields, again=True)
            except _client.SpawnerError as last:
                if not _client.no_worker(last):
                    with self._lock:
                        self._doubtful[fields['ref']] = {
                            'fields': fields, 'repeats': 0,
                            'next': time.monotonic() + _REPEAT_AFTER[0]}
                raise
        with self._lock:
            self._held[reply.pid] = reply
            self._reported.pop(reply.pid, None)
        return reply

    def _start_once(self, fields, again=False):
        reply = self._call('start', timeout=_client.START_TIMEOUT,
                           again=again, **fields)
        return self._handle_of(reply)

    @staticmethod
    def _handle_of(reply):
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
        """The caller has recorded the exit of this handle, which has
        exited: release it on the next pass and report nothing."""
        with self._lock:
            self._held[handle.pid] = handle
            self._reported[handle.pid] = handle

    def end(self, handle, ticket):
        """End a worker nobody supervises. Every pass sends KILL again until
        its handle reads `exited`; only then is it released. Nothing is
        reported, and `ticket` gets no other worker before that."""
        with self._lock:
            self._held.pop(handle.pid, None)
            self._ending[handle.pid] = (handle, ticket)

    def discard(self, handle):
        """Forget a handle taken from a run record that the spawner does
        not hold. Nothing is sent."""
        self._drop(handle)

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

    def poll(self):
        """Ask the spawner for exits, release the recorded ones and end the
        workers nobody supervises. Call it with no lock held.

        An error for one handle skips that handle, which counts as running
        and is asked for again in the next pass (`unread`). Only a spawner
        that gives no answer ends the pass."""
        with self._lock:
            before, self._unread = self._unread, {}
        try:
            self._release_reported()
            self._end_unowned()
            with self._lock:
                todo = [h for pid, h in self._held.items()
                        if pid not in self._reported]
            for handle in todo:
                try:
                    info = self._exit_of(handle)
                except _client.SpawnerError as exc:
                    self._skip(handle, exc)
                    continue
                if info is None:
                    continue
                with self._lock:
                    if self._reported.get(handle.pid) == handle:
                        continue  # a kill took it meanwhile
                    self._reported[handle.pid] = handle
                    self._ready.append((handle, info))
            # Last: a start that is still slow must not keep an exit back.
            self._settle_doubtful()
        except _client.SpawnerError as exc:
            # No answer is not an exit: every worker left counts as running.
            _say(f'exits not read: {exc.strerror}')
            with self._lock:  # what was not asked again stays as it was
                self._unread = {**before, **self._unread}
        for key, (handle, _ticket, code) in self.unread().items():
            if key not in before:
                _say(f'pid {handle.pid}: skipped, the spawner answers '
                     f'{code}; asked again every pass')

    def _skip(self, handle, exc, ticket=''):
        """The request for one handle failed: note it and let the pass go
        on. No answer at all is raised again and ends the pass."""
        if exc.code == _client.UNREACHABLE:
            raise exc
        with self._lock:
            self._unread[handle.handle_id] = (handle, ticket, exc.code)

    def unread(self):
        """{handle id: (Handle, ticket or '', error code)} of the workers
        whose request failed in the last `poll` while the spawner answered.
        `ticket` is known only for a worker nobody supervises."""
        with self._lock:
            return dict(self._unread)

    def collect(self):
        """The exits the last `poll` found, and those of the sidecars. Asks
        the spawner nothing."""
        with self._lock:
            ready, self._ready = self._ready, []
        return self._local.collect() + [info for _handle, info in ready]

    def _release_reported(self):
        with self._lock:
            waiting = {handle.pid for handle, _info in self._ready}
            reported = [h for h in self._reported.values()
                        if h.pid not in waiting]
        for handle in reported:
            try:
                reply = self._call('wait', handle=handle.handle_id,
                                   release=True)
                if _client.field(reply, 'state', str) != 'exited':
                    continue
            except _client.SpawnerError as exc:
                if exc.code != 'NO_SUCH_HANDLE':
                    self._skip(handle, exc)
                    continue
            self._drop(handle)

    def _settle_doubtful(self):
        """Find out about the starts that were reported as failed because no
        answer came. Each is on `held`, or its request is sent again with
        the same `ref`, which never makes a second worker, until the reply
        is definite. A worker found is ended: its step waits in the queue.
        """
        with self._lock:
            doubtful = dict(self._doubtful)
        if not doubtful:
            return
        try:
            found = {h.ref: h for h in self.held()}
        except _client.SpawnerError:
            if self.lost:
                raise
            found = {}
        for ref, item in doubtful.items():
            fields = item['fields']
            held = found.get(ref)
            if held is not None:
                handle = _sb.Handle(held.pid, held.start_ticks,
                                    _sb.KIND_WORKER, True, held.handle_id)
            elif time.monotonic() < item['next']:
                continue
            else:
                item['repeats'] += 1
                item['next'] = time.monotonic() + _REPEAT_AFTER[
                    min(item['repeats'], len(_REPEAT_AFTER) - 1)]
                try:
                    # Not through `_call`: the spawner answered `held` just
                    # now, so no answer here means that this one start is
                    # slow. The rest of the pass goes on.
                    handle = self._handle_of(_client.call(
                        self.socket_path, dict(fields, request='start'),
                        timeout=_client.TIMEOUT,
                        server_uid=self._server_uid))
                except _client.SpawnerError as exc:
                    if _client.no_worker(exc):
                        with self._lock:
                            self._doubtful.pop(ref, None)
                    elif exc.code == _client.UNREACHABLE:
                        return  # one wait a pass
                    continue
            _say(f'pid {handle.pid}: its start was reported as failed; '
                 f'ended')
            self.end(handle, fields['ticket'])
            with self._lock:
                self._doubtful.pop(ref, None)
            self._end_unowned()

    def unowned(self, rows):
        """The workers among `rows` (`held()`'s answer) that this backend
        knows nothing of. Call it after `held()` returned, with no start in
        progress."""
        with self._lock:
            known = {h.handle_id for table in (self._held, self._reported)
                     for h in table.values()}
            known |= {h.handle_id for h, _ticket in self._ending.values()}
            return [row for row in rows if row.handle_id not in known
                    and row.ref not in self._doubtful]

    def _end_unowned(self):
        with self._lock:
            todo = list(self._ending.values())
        for handle, ticket in todo:
            try:
                if self._exit_of(handle) is None:
                    self._call('signal', handle=handle.handle_id,
                               signal='KILL')
                    continue
                self._call('wait', handle=handle.handle_id, release=True)
            except _client.SpawnerError as exc:
                if exc.code != 'NO_SUCH_HANDLE':
                    self._skip(handle, exc, ticket)
                    continue
            with self._lock:
                self._ending.pop(handle.pid, None)

    def reap(self, handle):
        if not handle.handle_id:
            if handle.kind == _sb.KIND_SIDECAR:
                return self._local.reap(handle)
            return not _sb.alive_or_unknown(handle)
        with self._lock:
            # An exit `poll` found goes to the kill that asks first.
            self._ready = [r for r in self._ready if r[0] != handle]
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
        return _client.call(
            self.socket_path,
            {'request': 'job', 'argv': list(argv),
             'env': _client.request_env(env), 'cwd': str(cwd),
             'timeout_ms': int(timeout_secs * 1000)},
            timeout=timeout_secs + 10, server_uid=self._server_uid)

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
            # Not through `_call`: it runs beside the cycle and takes long,
            # so its outcome says nothing about the other requests.
            reply = _client.call(self.socket_path, {'request': 'probe'},
                                 timeout=_client.PROBE_TIMEOUT,
                                 server_uid=self._server_uid)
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
