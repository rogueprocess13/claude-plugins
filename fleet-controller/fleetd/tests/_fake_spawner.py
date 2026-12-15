"""A spawner for tests: the protocol of `docs/spawner-protocol.md`, in a
thread, as the test's own user.

It starts real processes, keeps an exited leader unreaped until its handle is
released, and writes the capture files, so a test can restart fleetd beside
it. It serves connections at the same time. It changes no user and has no
capability: `SO_PEERCRED` is replaced by `peer`, which a test sets, and
`openat2` by a check of every component. In the sweep "the worker uid" is
replaced by a mark in the environment that every process started here
inherits, since the test's own user runs much else.

Written from the protocol page, not from the client: the shared cases in
`fixtures/spawner/` hold it to the page.
"""

import base64
import errno
import fcntl
import json
import os
import re
import secrets
import select
import signal
import socket
import struct
import subprocess
import sys
import termios
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

MAX = 65536
_NAME = r'[A-Za-z0-9][A-Za-z0-9_-]{0,127}-gen[0-9]{1,9}\.'
NAME = re.compile(_NAME + r'(json|ndjson|stderr)\Z')
NAMES = {'stdout': re.compile(_NAME + r'(json|ndjson)\Z'),
         'stderr': re.compile(_NAME + r'stderr\Z')}
PROBE_ITEMS = ('2', '3', '4', '5', '7', '9', '10', '11', '12', '13')

# Sets the identity pair after the fork, as the real one does, then execs.
LAUNCH = (
    'import ctypes,json,os,sys\n'
    'ctypes.CDLL(None).prctl(36,1,0,0,0)\n'  # PR_SET_CHILD_SUBREAPER
    'if os.isatty(0):\n'  # a shell: its controlling terminal
    ' import fcntl,termios;fcntl.ioctl(0,termios.TIOCSCTTY,0)\n'
    's=open("/proc/self/stat").read();t=s[s.rfind(")")+2:].split()[19]\n'
    'e=json.loads(sys.argv[1])\n'
    'if sys.argv[2]=="1":\n'
    ' e["FLEET_WORKER_PID"]=str(os.getpid());e["FLEET_WORKER_START_TICKS"]=t\n'
    'fd=int(sys.argv[3])\n'
    'try: os.execve(sys.argv[4],sys.argv[4:],e)\n'
    'except OSError as x: os.write(fd,str(x.errno).encode());os._exit(127)\n')


class Refused(Exception):
    def __init__(self, code, detail=None, **extra):
        super().__init__(code)
        self.reply = {'v': 1, 'ok': False, 'error': code, **extra}
        if detail is not None:
            self.reply['detail'] = detail


def _is(kind):
    return lambda v: isinstance(v, kind) and not (
        kind is int and isinstance(v, bool))


def _text(pattern):
    return lambda v: isinstance(v, str) and re.fullmatch(pattern, v)


def _clean(v):
    try:
        return isinstance(v, str) and '\0' not in v and v.encode() is not None
    except UnicodeEncodeError:
        return False


def _range(low, high):
    return lambda v: _is(int)(v) and low <= v <= high


def _argv(v):
    return (isinstance(v, list) and 1 <= len(v) <= 256
            and all(_clean(a) for a in v) and v[0].startswith('/'))


def _env(v):
    return (isinstance(v, dict) and len(v) <= 1024 and all(
        re.fullmatch('[A-Za-z_][A-Za-z0-9_]*', k) and _clean(x)
        for k, x in v.items()))


def _path(v):
    return _clean(v) and v.startswith('/')


def _capture(v):
    return (isinstance(v, dict) and set(v) == {'stdout', 'stderr'}
            and all(isinstance(x, str) for x in v.values()))


JOB = {'argv': (_argv, True), 'env': (_env, True), 'cwd': (_path, True),
       'timeout_ms': (_range(1, 600000), True)}
# request -> field -> (check, required)
FIELDS = {
    'start': {
        'ref': (_text('[A-Za-z0-9_-]{1,64}'), True),
        'kind': (lambda v: v in ('worker', 'service'), True),
        'argv': (_argv, True), 'env': (_env, True), 'cwd': (_path, True),
        'ticket': (_text('[A-Za-z0-9][A-Za-z0-9_-]{0,63}'), False),
        'generation': (_range(0, 999999999), False),
        'phase': (_text('[A-Za-z0-9_-]{0,32}'), False),
        'session_id': (_text('[A-Za-z0-9_-]{0,64}'), False),
        'capture': (_capture, False)},
    'signal': {'handle': (_is(str), True),
               'signal': (lambda v: v in ('INT', 'TERM', 'KILL'), True)},
    'alive': {'handle': (_is(str), False),
              'session': (_range(2, 2 ** 31), False)},
    'wait': {'handle': (_is(str), True), 'release': (_is(bool), False)},
    'held': {}, 'probe': {}, 'mode': {},
    'job': JOB, 'selftest': JOB,
    'shell': {'rows': (_range(1, 1000), True),
              'cols': (_range(1, 1000), True)},
    'capture-remove': {'name': (_is(str), True)},
}


def _parent(pid):
    stat = Path(f'/proc/{pid}/stat').read_text()
    return int(stat[stat.rfind(')') + 2:].split()[1])


def _ticks_and_session(pid):
    """(start ticks, session, whether it is a zombie). State `Z` with more
    than one thread is a process that still runs."""
    stat = Path(f'/proc/{pid}/stat').read_text()
    rest = stat[stat.rfind(')') + 2:].split()
    return int(rest[19]), int(rest[3]), (rest[0] == 'Z'
                                                and int(rest[17]) <= 1)


class FakeSpawner:
    """`with FakeSpawner(root) as sp:` serves on `sp.socket_path`."""

    def __init__(self, root, workspace=None, allow=None, env_allow=None,
                 limit=64, job_limit=32, shell_grace=600):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        self.socket_path = str(self.root / 'spawner.sock')
        self.capture_dir = self.root / 'capture'
        self.capture_dir.mkdir(exist_ok=True)
        self.workspace = Path(workspace or self.root)
        self.allow = allow            # [(kind, path, [args])] or None: any
        self.env_allow = env_allow    # names, or None: any not refused
        self.limit = limit
        self.job_limit = job_limit
        self.jobs = 0
        self.shell_grace = shell_grace  # seconds an exited shell is kept
        self.capture_max = None
        self.peer = 'control'
        self.mode = {'two_user': 1, 'managed': 0}
        self.probe_failed = {}        # item -> (path, errno)
        self.log = []                 # the requests that passed the checks
        self.drop_replies = 0         # next N start replies are not sent
        self.down = False             # close every connection at once
        self.hang = False             # read nothing, answer nothing
        self.deaf = 0                 # next N signals are not delivered
        self.probe_delay = 0
        self.test_build = True
        self.stopping = False
        self.start_delay = 0          # seconds a start takes after its checks
        self.sweep_stuck = False      # a sweep that does not finish
        self.handles = {}
        self.starts = {}              # ref -> a start, in progress or held
        self.lock = threading.RLock()
        # A fork and its entry in `leaders` are one step for the sweep.
        self.fork_lock = threading.Lock()
        self.leaders = set()
        self.mark = secrets.token_hex(16)

    # ── server ────────────────────────────────────────────────────────────

    def __enter__(self):
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(self.socket_path)
        self._sock.listen(64)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, *_exc):
        self.stopping = True
        self._sock.shutdown(socket.SHUT_RDWR)
        self._sock.close()
        self._thread.join(5)
        os.unlink(self.socket_path)
        self.sweep_stuck = False
        for item in list(self.handles.values()):
            if not item['exited']:
                os.killpg(item['pid'], signal.SIGKILL)
            item['done'].wait(10)
            self._reap(item['proc'])

    def _serve(self):
        while True:
            try:
                conn, _ = self._sock.accept()
            except OSError:
                return
            threading.Thread(target=self._one, args=(conn, self.peer),
                             daemon=True).start()

    def _one(self, conn, peer):
        with conn:
            if self.down:
                return
            while self.hang and not self.stopping:
                time.sleep(0.01)
            fd = shell = None
            try:
                if peer == 'worker':
                    raise Refused('PEER_REFUSED')
                request = self._read(conn)
                if request is None:
                    return
                reply, fd = self._handle(request, peer)
                if fd is not None:
                    shell = self.handles[reply['handle']]
                if request['request'] == 'start' and self.drop_replies:
                    self.drop_replies -= 1
                    return
            except Refused as exc:
                reply = exc.reply
            data = json.dumps(reply).encode() + b'\n'
            assert len(data) <= MAX
            delivered = False
            try:
                if fd is None:
                    conn.sendall(data)
                else:
                    delivered = socket.send_fds(
                        conn, [data], [fd]) == len(data)
            except OSError:
                pass
            finally:
                if fd is not None:
                    os.close(fd)
            if shell:
                threading.Thread(
                    target=self._release_shell, daemon=True, args=(
                        shell, self.shell_grace
                        if delivered and peer != 'root' else 0)).start()

    def _release_shell(self, item, grace):
        """Release a shell's handle `grace` seconds after it exited, when no
        `wait` did."""
        item['done'].wait()
        time.sleep(grace)
        with self.lock:
            if item['handle'] in self.handles:
                self._release(item)

    @staticmethod
    def _read(conn):
        conn.settimeout(5)
        got = b''
        while b'\n' not in got[:MAX]:
            if len(got) >= MAX:
                raise Refused('TOO_LONG')
            try:
                chunk, fds, _, _ = socket.recv_fds(conn, MAX - len(got), 8)
            except OSError:
                return None
            for fd in fds:
                os.close(fd)
            if fds:
                raise Refused('BAD_FIELD', 'descriptor')
            if not chunk:
                return None
            got += chunk

        def once(pairs):
            if len({k for k, _ in pairs}) != len(pairs):
                raise ValueError('key twice')
            return dict(pairs)
        try:
            request = json.loads(got[:got.index(b'\n')].decode(),
                                 object_pairs_hook=once)
        except (ValueError, RecursionError):
            raise Refused('BAD_JSON') from None
        if not isinstance(request, dict):
            raise Refused('BAD_JSON')
        return request

    def _handle(self, request, peer):
        fields = dict(request)
        if fields.pop('v', None) != 1 or request['v'] is True:
            raise Refused('VERSION_UNSUPPORTED', versions=[1])
        name = fields.pop('request', None)
        if not isinstance(name, str) or name not in FIELDS or (
                name == 'selftest' and not self.test_build):
            raise Refused('UNKNOWN_REQUEST')
        if peer == 'root' and name not in ('shell', 'mode', 'selftest'):
            raise Refused('PEER_REFUSED')
        known = FIELDS[name]
        for key in fields:
            if key not in known:
                raise Refused('UNKNOWN_FIELD', key)
        required = {k for k, (_, need) in known.items() if need}
        if name == 'start' and fields.get('kind') == 'worker':
            required |= {'ticket', 'generation', 'capture'}
        for key in sorted(required):
            if key not in fields:
                raise Refused('MISSING_FIELD', key)
        for key, value in fields.items():
            if not known[key][0](value):
                raise Refused('BAD_FIELD', key)
        if name == 'alive' and len(fields) != 1:
            raise Refused('BAD_FIELD', 'handle')
        self.log.append(dict(fields, request=name))
        answer = getattr(self, '_do_' + name.replace('-', '_'))(fields)
        fd = answer.pop('_fd', None)
        return dict(answer, v=1, ok=True), fd

    # ── the checks of a start ─────────────────────────────────────────────

    def _check_allow(self, kind, argv):
        if self.allow is not None and (
                (kind, argv[0], argv[1:]) not in self.allow):
            raise Refused('EXECUTABLE_REFUSED')

    def _check_env(self, env):
        for name in env:
            if name in ('FLEET_WORKER_PID', 'FLEET_WORKER_START_TICKS'):
                continue
            up = name.upper()
            if (name in ('PATH', 'HOME', 'TMPDIR', 'BASH_ENV', 'ENV',
                         'LINEAR_API_KEY', 'GITHUB_PERSONAL_ACCESS_TOKEN',
                         'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN')
                    or name.startswith(('LD_', 'PYTHON'))
                    or 'SLACK' in up or 'SMTP' in up
                    or re.search('DASHBOARD.*(TOKEN|SECRET)', up)
                    or re.match('FLEETD_.*TOKEN', up)
                    or (self.env_allow is not None
                        and name not in self.env_allow)):
                raise Refused('ENV_REFUSED', name)
        return {'PATH': os.defpath, 'HOME': str(self.root), **{
            k: v for k, v in env.items() if not k.startswith('FLEET_WORKER_')}}

    def _check_cwd(self, cwd):
        here = str(self.workspace)
        if cwd != here and not cwd.startswith(here + '/'):
            raise Refused('CWD_REFUSED')
        at = here
        for part in cwd[len(here):].split('/'):
            at = os.path.join(at, part) if part else at
            if part == '..' or os.path.islink(at) or not os.path.isdir(at):
                raise Refused('CWD_REFUSED')

    # ── requests ──────────────────────────────────────────────────────────

    def _do_start(self, f):
        same = {'phase': '', 'session_id': '', 'ticket': '', 'generation': 0,
                'capture': None, **f}
        with self.lock:
            if self.stopping:
                raise Refused('STOPPING')
            first = self.starts.get(f['ref'])
            if first is None:
                self._check_start(f)
                mine = {'fields': same, 'ended': threading.Event(),
                        'reply': None, 'error': None}
                self.starts[f['ref']] = mine
        if first is not None:
            if first['fields'] != same:
                raise Refused('BAD_FIELD', 'ref')
            first['ended'].wait()
            if first['error'] is not None:
                raise first['error']
            return dict(first['reply'])
        try:
            time.sleep(self.start_delay)
            item = self._new_item(same)
        except Refused as exc:
            mine['error'] = exc
            with self.lock:
                del self.starts[f['ref']]
            mine['ended'].set()
            raise
        mine['reply'] = self._started(item)
        mine['ended'].set()
        return dict(mine['reply'])

    def _check_start(self, f):
        if len(self.starts) >= self.limit:
            raise Refused('LIMIT_REACHED')
        self._check_allow(f['kind'], f['argv'])
        self._check_env(f['env'])
        self._check_cwd(f['cwd'])
        names = f.get('capture')
        if names and (
                names['stdout'] == names['stderr']
                or not all(NAMES[s].match(n) for s, n in names.items())
                or self._busy_names() & set(names.values())):
            raise Refused('CAPTURE_NAME_REFUSED')

    def _busy_names(self):
        """The names of every start in progress and every running handle."""
        done = {i['ref'] for i in self.handles.values()
                if i['done'].is_set()}
        return {n for ref, s in self.starts.items()
                if ref not in done and s['fields']['capture']
                for n in s['fields']['capture'].values()}

    def _new_item(self, f, terminal=None):
        proc = self._spawn(f['argv'], self._check_env(f['env']), f['cwd'],
                           True, terminal)
        item = {
            'handle': 'h-' + secrets.token_hex(8), 'pid': proc.pid,
            'start_ticks': _ticks_and_session(proc.pid)[0],
            'started_at': datetime.now(timezone.utc).strftime(
                '%Y-%m-%dT%H:%M:%SZ'),
            'exit': None, 'truncated': {'stdout': False, 'stderr': False},
            'proc': proc, 'exited': False, 'done': threading.Event(),
            **{k: f[k] for k in ('ref', 'kind', 'ticket', 'generation',
                                 'phase', 'session_id', 'capture')}}
        with self.lock:
            self.handles[item['handle']] = item
        threading.Thread(target=self._watch, args=(item,),
                         daemon=True).start()
        return item

    def _spawn(self, argv, env, cwd, inject, terminal=None):
        told, tell = os.pipe()
        os.set_inheritable(tell, False)
        # `pass_fds` keeps it over the first exec; the launcher's own exec
        # must close it, so it is marked again there by /proc's own rule:
        # a worker that holds it would keep `read` below waiting.
        launcher = ('import fcntl,sys;fcntl.fcntl(int(sys.argv[3]),'
                    'fcntl.F_SETFD,fcntl.FD_CLOEXEC)\n' + LAUNCH)
        env = {**env, 'FAKE_SPAWNER_MARK': self.mark}
        with self.fork_lock:
            proc = subprocess.Popen(
                [sys.executable, '-I', '-c', launcher, json.dumps(env),
                 '1' if inject else '0', str(tell), *argv],
                stdin=terminal or subprocess.DEVNULL,
                stdout=terminal or subprocess.PIPE,
                stderr=terminal or subprocess.PIPE, cwd=cwd, env={}, pass_fds=(tell,),
                start_new_session=True)
            self.leaders.add(proc.pid)
        os.close(tell)
        with open(told) as pipe:
            failed = pipe.read()
        if failed:
            for pipe in filter(None, (proc.stdout, proc.stderr)):
                pipe.close()
            self._reap(proc)
            raise Refused('START_FAILED', errno.errorcode[int(failed)])
        return proc

    @staticmethod
    def _started(item):
        return {k: item[k] for k in ('handle', 'pid', 'start_ticks')}

    def _capture(self, item, stream):
        """The sink of one stream: appends to its file up to the limit."""
        out = None
        size = 0
        try:
            if item['capture']:
                path = self.capture_dir / item['capture'][stream]
                out = open(path, 'ab', buffering=0)
                size = path.stat().st_size
        except OSError:
            item['truncated'][stream] = True

        def write(data):
            nonlocal size
            if out is None:
                return
            if data is None:
                out.close()
                return
            if self.capture_max is not None and (
                    size + len(data) > self.capture_max):
                data = data[:max(0, self.capture_max - size)]
                item['truncated'][stream] = True
            out.write(data)
            size += len(data)
        return write

    @staticmethod
    def _pump(pipe, write, swept):
        """Read `pipe` to its end, or until it is empty after the sweep."""
        # Not `select`, which takes no descriptor above 1023.
        ready = select.poll()
        ready.register(pipe, select.POLLIN)
        while True:
            last = swept.is_set()
            if ready.poll(0 if last else 50):
                data = os.read(pipe.fileno(), 65536)
                if not data:
                    break
                write(data)
            elif last:
                break
        pipe.close()
        write(None)

    def _finish(self, proc, sinks, timeout=None, on_exit=None):
        """Wait for a leader, sweep, read the rest of its output. Returns
        (exit type, code, timed out); the leader stays a zombie."""
        swept = threading.Event()
        pumps = [threading.Thread(target=self._pump, args=(pipe, sink, swept),
                                  daemon=True)
                 for pipe, sink in zip((proc.stdout, proc.stderr), sinks)
                 if pipe]
        for pump in pumps:
            pump.start()
        end = None if timeout is None else time.monotonic() + timeout
        late = False
        while True:
            wait = os.WEXITED | os.WNOWAIT | (os.WNOHANG if end else 0)
            got = os.waitid(os.P_PID, proc.pid, wait)
            if got is not None:
                break
            if not late and time.monotonic() > end:
                late = True
                os.killpg(proc.pid, signal.SIGKILL)
            time.sleep(0.01)
        if on_exit:
            on_exit()
        self._sweep()
        swept.set()
        for pump in pumps:
            pump.join()
        kind = 'exit' if got.si_code == os.CLD_EXITED else 'signal'
        return kind, got.si_status, late

    def _watch(self, item):
        kind, code, _ = self._finish(
            item['proc'], [self._capture(item, s)
                           for s in ('stdout', 'stderr')],
            on_exit=lambda: item.update(exited=True))
        item['exit'] = (kind, code)
        item['done'].set()

    # ── the sweep ─────────────────────────────────────────────────────────

    def _sweep(self):
        while True:
            with self.fork_lock:
                left = self._sweep_pass()
            if not left and not self.sweep_stuck:
                return
            time.sleep(0.01)

    def _sweep_pass(self):
        """End what no live handle owns. Returns how many processes were
        ended or could not be judged. Simpler than the page: nothing is
        stopped for the look, so a process that forks fast can escape it."""
        live = set()
        for pid in self.leaders:
            try:
                if not _ticks_and_session(pid)[2]:
                    live.add(pid)
            except OSError:
                pass
        mark = f'FAKE_SPAWNER_MARK={self.mark}'.encode()
        count = 0
        for entry in os.listdir('/proc'):
            if not entry.isdigit():
                continue
            try:
                _, session, zombie = _ticks_and_session(entry)
                # A zombie's environment is empty, and that of a process
                # whose first thread ended cannot be read.
                if session not in self.leaders and (
                        mark not in Path(f'/proc/{entry}/environ')
                        .read_bytes()):
                    continue
            except (OSError, IndexError, ValueError):
                continue
            if zombie or session in live:
                continue
            verdict = self._owned(int(entry), live)
            if verdict is True:
                continue
            count += 1
            if verdict is False:
                try:
                    os.kill(int(entry), signal.SIGKILL)
                except ProcessLookupError:
                    pass
        return count

    @staticmethod
    def _owned(pid, live):
        """Whether the parent chain of `pid` reaches a live leader; None
        when it cannot be read to its end."""
        while pid > 1 and pid != os.getpid():
            if pid in live:
                return True
            try:
                pid = _parent(pid)
            except (OSError, IndexError, ValueError):
                return None
        return False

    def _session(self, sid):
        out = []
        for entry in os.listdir('/proc'):
            if entry.isdigit():
                try:
                    _, session, zombie = _ticks_and_session(entry)
                except (OSError, IndexError, ValueError):
                    continue
                if session == sid and not zombie:
                    out.append(int(entry))
        return out

    def _reap(self, proc):
        with self.fork_lock:
            self.leaders.discard(proc.pid)
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            pass

    def _get(self, handle):
        item = self.handles.get(handle)
        if item is None:
            raise Refused('NO_SUCH_HANDLE')
        return item

    def _do_signal(self, f):
        item = self._get(f['handle'])
        if _ticks_and_session(item['pid'])[2] or item['exited']:
            return {'sent': False}
        if self.deaf:
            self.deaf -= 1
            return {'sent': True}
        # Once to each process of the group, the leader included. The sweep
        # after a KILL is the one after the leader's exit.
        os.killpg(item['pid'], getattr(signal, 'SIG' + f['signal']))
        return {'sent': True}

    def _do_alive(self, f):
        if 'session' in f:
            return {'alive': bool(self._session(f['session']))}
        return {'alive': not self._get(f['handle'])['done'].is_set()}

    def _do_wait(self, f):
        with self.lock:
            item = self._get(f['handle'])
            if not item['done'].is_set():
                return {'state': 'running'}
            if f.get('release'):
                self._release(item)
            return {'state': 'exited', 'exit_type': item['exit'][0],
                    'exit_code': item['exit'][1],
                    'truncated': dict(item['truncated'])}

    def _release(self, item):
        self._reap(item['proc'])
        del self.handles[item['handle']]
        del self.starts[item['ref'] or item['handle']]

    def _do_held(self, _f):
        rows = []
        for item in list(self.handles.values()):
            done = item['done'].is_set()
            row = {k: item[k] for k in (
                'handle', 'ref', 'kind', 'ticket', 'generation', 'phase',
                'session_id', 'pid', 'start_ticks', 'started_at', 'capture')}
            row.update(state='exited' if done else 'running',
                       exit_type=item['exit'][0] if done else None,
                       exit_code=item['exit'][1] if done else None,
                       truncated=dict(item['truncated']))
            rows.append(row)
        return {'handles': rows}

    def _do_probe(self, _f):
        time.sleep(self.probe_delay)
        failed = [{'item': i, 'path': p, 'errno': e}
                  for i, (p, e) in self.probe_failed.items()]
        return {'result': 'fail' if failed else 'ok',
                'items': {i: 'fail' if i in self.probe_failed else 'ok'
                          for i in PROBE_ITEMS},
                'failed': failed[:100], 'failed_total': len(failed)}

    def _do_mode(self, _f):
        return dict(self.mode)

    def _do_job(self, f, listed=True):
        if self.stopping:
            raise Refused('STOPPING')
        with self.lock:
            if self.jobs >= self.job_limit:
                raise Refused('LIMIT_REACHED')
            self.jobs += 1
        try:
            return self._run_job(f, listed)
        finally:
            with self.lock:
                self.jobs -= 1

    def _run_job(self, f, listed):
        if listed:
            self._check_allow('job', f['argv'])
        env = self._check_env(f['env'])
        self._check_cwd(f['cwd'])
        proc = self._spawn(f['argv'], env, f['cwd'], False)
        got = ([], [])
        kind, code, late = self._finish(
            proc, [lambda d, o=o: o.append(d) if d else None for o in got],
            timeout=f['timeout_ms'] / 1000)
        self._reap(proc)
        out, err = (b''.join(o) for o in got)
        return {'exit_type': kind, 'exit_code': code, 'timed_out': late,
                'stdout': base64.b64encode(out[:32768]).decode(),
                'stderr': base64.b64encode(err[:8192]).decode(),
                'stdout_truncated': len(out) > 32768,
                'stderr_truncated': len(err) > 8192}

    def _do_selftest(self, f):
        return self._do_job(f, listed=False)

    def _do_shell(self, f):
        same = {'argv': ['/bin/bash', '--noprofile', '--norc', '-i'],
                'env': {}, 'cwd': str(self.workspace), 'ref': '',
                'kind': 'shell', 'ticket': '', 'generation': 0, 'phase': '',
                'session_id': '', 'capture': None}
        with self.lock:
            if self.stopping:
                raise Refused('STOPPING')
            if len(self.starts) >= self.limit:
                raise Refused('LIMIT_REACHED')
            master, slave = os.openpty()
            try:
                fcntl.ioctl(master, termios.TIOCSWINSZ,
                            struct.pack('4H', f['rows'], f['cols'], 0, 0))
                item = self._new_item(same, slave)
            except Refused:
                os.close(master)
                raise
            finally:
                os.close(slave)
            self.starts[item['handle']] = {'fields': same}
        return dict(self._started(item), _fd=master)

    def _do_capture_remove(self, f):
        if not NAME.match(f['name']):
            raise Refused('CAPTURE_NAME_REFUSED')
        with self.lock:
            if f['name'] in self._busy_names():
                raise Refused('CAPTURE_IN_USE')
        try:
            os.unlink(self.capture_dir / f['name'])
        except FileNotFoundError:
            return {'removed': False}
        return {'removed': True}
