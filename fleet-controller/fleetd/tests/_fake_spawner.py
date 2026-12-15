"""A spawner for tests: the protocol of `docs/spawner-protocol.md`, in a
thread, as the test's own user.

It starts real processes, keeps an exited leader unreaped until its handle is
released, and writes the capture files, so a test can restart fleetd beside
it. It changes no user and has no capability: `SO_PEERCRED` is replaced by
`peer`, which a test sets, and `openat2` by a check of every component.

Written from the protocol page, not from the client: the shared cases in
`fixtures/spawner/` hold it to the page.
"""

import base64
import errno
import json
import os
import re
import secrets
import signal
import socket
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

MAX = 65536
NAME = re.compile(
    r'[A-Za-z0-9][A-Za-z0-9_-]{0,127}-gen[0-9]{1,9}\.(json|ndjson|stderr)\Z')
PROBE_ITEMS = ('2', '3', '4', '5', '7', '9', '10', '11', '12', '13')

# Sets the identity pair after the fork, as the real one does, then execs.
LAUNCH = (
    'import json,os,sys\n'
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


def _ticks_and_session(pid):
    stat = Path(f'/proc/{pid}/stat').read_text()
    rest = stat[stat.rfind(')') + 2:].split()
    return int(rest[19]), int(rest[3]), rest[0]


class FakeSpawner:
    """`with FakeSpawner(root) as sp:` serves on `sp.socket_path`."""

    def __init__(self, root, workspace=None, allow=None, env_allow=None,
                 limit=64):
        self.root = Path(root)
        self.root.mkdir(parents=True, exist_ok=True)
        self.socket_path = str(self.root / 'spawner.sock')
        self.capture_dir = self.root / 'capture'
        self.capture_dir.mkdir(exist_ok=True)
        self.workspace = Path(workspace or self.root)
        self.allow = allow            # [(kind, path, [args])] or None: any
        self.env_allow = env_allow    # names, or None: any not refused
        self.limit = limit
        self.capture_max = None
        self.peer = 'control'
        self.mode = {'two_user': 1, 'managed': 0}
        self.probe_failed = {}        # item -> (path, errno)
        self.log = []                 # the requests that passed the checks
        self.drop_replies = 0         # next N start replies are not sent
        self.down = False             # close every connection at once
        self.test_build = True
        self.stopping = False
        self.handles = {}
        self.lock = threading.RLock()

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
        for item in list(self.handles.values()):
            self._kill_session(item['pid'])
            item['done'].wait(5)
            self._reap(item)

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
            fd = None
            try:
                if peer == 'worker':
                    raise Refused('PEER_REFUSED')
                request = self._read(conn)
                if request is None:
                    return
                reply, fd = self._handle(request, peer)
                if request['request'] == 'start' and self.drop_replies:
                    self.drop_replies -= 1
                    return
            except Refused as exc:
                reply = exc.reply
            data = json.dumps(reply).encode() + b'\n'
            assert len(data) <= MAX
            try:
                if fd is None:
                    conn.sendall(data)
                else:
                    socket.send_fds(conn, [data], [fd])
                    os.close(fd)
            except OSError:
                return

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
        with self.lock:
            if self.stopping:
                raise Refused('STOPPING')
            for item in self.handles.values():
                if item['ref'] == f['ref']:
                    return self._started(item)
            if len(self.handles) >= self.limit:
                raise Refused('LIMIT_REACHED')
            self._check_allow(f['kind'], f['argv'])
            env = self._check_env(f['env'])
            self._check_cwd(f['cwd'])
            names = f.get('capture')
            if names:
                busy = {n for i in self.handles.values()
                        if not i['done'].is_set() and i['capture']
                        for n in i['capture'].values()}
                if (names['stdout'] == names['stderr']
                        or not all(NAME.match(n) for n in names.values())
                        or busy & set(names.values())):
                    raise Refused('CAPTURE_NAME_REFUSED')
            proc = self._spawn(f['argv'], env, f['cwd'], True)
            ticks = _ticks_and_session(proc.pid)[0]
            item = {
                'handle': 'h-' + secrets.token_hex(8), 'ref': f['ref'],
                'kind': f['kind'], 'ticket': f.get('ticket', ''),
                'generation': f.get('generation', 0),
                'phase': f.get('phase', ''),
                'session_id': f.get('session_id', ''), 'pid': proc.pid,
                'start_ticks': ticks,
                'started_at': datetime.now(timezone.utc).strftime(
                    '%Y-%m-%dT%H:%M:%SZ'),
                'capture': names, 'exit': None,
                'truncated': {'stdout': False, 'stderr': False},
                'proc': proc, 'done': threading.Event()}
            self.handles[item['handle']] = item
            threading.Thread(target=self._watch, args=(item,),
                             daemon=True).start()
            return self._started(item)

    def _spawn(self, argv, env, cwd, inject):
        told, tell = os.pipe()
        os.set_inheritable(tell, False)
        # `pass_fds` keeps it over the first exec; the launcher's own exec
        # must close it, so it is marked again there by /proc's own rule:
        # a worker that holds it would keep `read` below waiting.
        launcher = ('import fcntl,sys;fcntl.fcntl(int(sys.argv[3]),'
                    'fcntl.F_SETFD,fcntl.FD_CLOEXEC)\n' + LAUNCH)
        proc = subprocess.Popen(
            [sys.executable, '-I', '-c', launcher, json.dumps(env),
             '1' if inject else '0', str(tell), *argv],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, cwd=cwd, env={}, pass_fds=(tell,),
            start_new_session=True)
        os.close(tell)
        with open(told) as pipe:
            failed = pipe.read()
        if failed:
            proc.communicate()
            raise Refused('START_FAILED', errno.errorcode[int(failed)])
        return proc

    @staticmethod
    def _started(item):
        return {k: item[k] for k in ('handle', 'pid', 'start_ticks')}

    def _pump(self, item, stream):
        pipe = getattr(item['proc'], stream)
        out = None
        size = 0
        try:
            if item['capture']:
                path = self.capture_dir / item['capture'][stream]
                out = open(path, 'ab', buffering=0)
                size = path.stat().st_size
        except OSError:
            item['truncated'][stream] = True
        while True:
            data = pipe.read1(65536)
            if not data:
                break
            if out is None:
                continue
            if self.capture_max is not None and (
                    size + len(data) > self.capture_max):
                data = data[:max(0, self.capture_max - size)]
                item['truncated'][stream] = True
            out.write(data)
            size += len(data)
        pipe.close()
        if out is not None:
            out.close()

    def _watch(self, item):
        pumps = [threading.Thread(target=self._pump, args=(item, s),
                                  daemon=True) for s in ('stdout', 'stderr')]
        for pump in pumps:
            pump.start()
        got = os.waitid(os.P_PID, item['pid'], os.WEXITED | os.WNOWAIT)
        self._kill_session(item['pid'], leader=False)
        for pump in pumps:
            pump.join()
        kind = 'exit' if got.si_code == os.CLD_EXITED else 'signal'
        item['exit'] = (kind, got.si_status)
        item['done'].set()

    def _session(self, sid):
        out = []
        for entry in os.listdir('/proc'):
            if entry.isdigit():
                try:
                    _, session, state = _ticks_and_session(entry)
                except (OSError, IndexError, ValueError):
                    continue
                if session == sid and state != 'Z':
                    out.append(int(entry))
        return out

    def _kill_session(self, sid, leader=True):
        for _ in range(100):
            left = [p for p in self._session(sid) if leader or p != sid]
            if not left:
                return
            for pid in left:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            time.sleep(0.01)

    @staticmethod
    def _reap(item):
        try:
            item['proc'].wait(5)
        except subprocess.TimeoutExpired:
            pass

    def _get(self, handle):
        item = self.handles.get(handle)
        if item is None:
            raise Refused('NO_SUCH_HANDLE')
        return item

    def _do_signal(self, f):
        item = self._get(f['handle'])
        _, _, state = _ticks_and_session(item['pid'])
        if state == 'Z' or item['done'].is_set():
            return {'sent': False}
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
                self._reap(item)
                del self.handles[f['handle']]
            return {'state': 'exited', 'exit_type': item['exit'][0],
                    'exit_code': item['exit'][1],
                    'truncated': dict(item['truncated'])}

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
        if listed:
            self._check_allow('job', f['argv'])
        env = self._check_env(f['env'])
        self._check_cwd(f['cwd'])
        proc = self._spawn(f['argv'], env, f['cwd'], False)
        late = False
        try:
            out, err = proc.communicate(timeout=f['timeout_ms'] / 1000)
        except subprocess.TimeoutExpired:
            late = True
            self._kill_session(proc.pid)
            out, err = proc.communicate()
        code = proc.returncode
        return {'exit_type': 'signal' if code < 0 else 'exit',
                'exit_code': abs(code), 'timed_out': late,
                'stdout': base64.b64encode(out[:32768]).decode(),
                'stderr': base64.b64encode(err[:8192]).decode(),
                'stdout_truncated': len(out) > 32768,
                'stderr_truncated': len(err) > 8192}

    def _do_selftest(self, f):
        return self._do_job(f, listed=False)

    def _do_shell(self, _f):
        # No pseudo terminal here: fleetd never asks for a shell.
        raise Refused('INTERNAL')

    def _do_capture_remove(self, f):
        if not NAME.match(f['name']):
            raise Refused('CAPTURE_NAME_REFUSED')
        for item in self.handles.values():
            if (item['capture'] and not item['done'].is_set()
                    and f['name'] in item['capture'].values()):
                raise Refused('CAPTURE_IN_USE')
        try:
            os.unlink(self.capture_dir / f['name'])
        except FileNotFoundError:
            return {'removed': False}
        return {'removed': True}
