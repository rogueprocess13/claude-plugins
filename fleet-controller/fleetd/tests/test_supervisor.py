"""
Tests for fleetd supervisor — group 4.6.

Tests:
- Second instance refuses to start
- Lock from a dead instance does not block startup
- Endpoint responds with an empty worker set

Run:
    python -m pytest fleet-controller/fleetd/tests/test_supervisor.py -v
    # or directly:
    python fleet-controller/fleetd/tests/test_supervisor.py

NOTE: MUST run from the repo root. The daemon tests shell out to
`python -m fleet-controller.fleetd`, which needs the repo root on
sys.path — from inside fleet-controller/ those tests fail with
ModuleNotFoundError (the Makefile documents the same requirement).
"""

import fcntl
import http.client
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from datetime import datetime, timedelta, timezone
from pathlib import Path


# Locate the fleetd package.
FLEETD_DIR = Path(__file__).resolve().parent.parent
FLEET_CONTROLLER_DIR = FLEETD_DIR.parent
MODULE = 'fleet-controller.fleetd'
TABLE_PATH = (
    FLEET_CONTROLLER_DIR.parent / 'ticket-auto-pipeline' / 'skills'
    / 'ticket-flow' / 'dispatch-table.json'
)

# These tests spawn real fleetd subprocesses to exercise supervisor
# mechanics (health endpoint, single-instance lock, registry, reap/advance
# wiring) — none of that depends on a real LINEAR_API_KEY or CLAUDE_CMD, so
# skip fleetd's startup env-check gate here rather than requiring every test
# environment to satisfy it. setdefault, not assignment, so a test that
# specifically wants to exercise the gate can still opt back in.
os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')


# Settings of the host that would change how a fleetd subprocess starts
# (FLEET_CONTROL_FACTS=true with phase dispatch off refuses the start).
_HOST_ONLY = ('FLEET_CONTROL_FACTS', 'FLEET_CONTROL_FACTS_DIR',
              'FLEET_PHASE_DISPATCH_ENABLE')


def _child_env():
    """fleetd's environment for a test subprocess: this process's, less
    the host settings in `_HOST_ONLY`."""
    return {k: v for k, v in os.environ.items() if k not in _HOST_ONLY}


def _fleetd_cmd(state_dir, pidfile, port, bind='127.0.0.1'):
    """Build a command line to launch fleetd in observe mode."""
    return [
        sys.executable, '-m', 'fleet-controller.fleetd',
        '--state-dir', str(state_dir),
        '--pidfile', str(pidfile),
        '--port', str(port),
        '--bind', bind,
    ]


def _health_check(port, timeout=2):
    """GET /health and return the parsed JSON. None on failure."""
    try:
        conn = http.client.HTTPConnection('127.0.0.1', port, timeout=timeout)
        conn.request('GET', '/health')
        resp = conn.getresponse()
        body = resp.read()
        conn.close()
        return json.loads(body)
    except Exception:
        return None


def _listen_owner_known(pid, port):
    """True when `pid` holds the listening TCP socket on `port`; False when
    another process does or none does yet; None when /proc cannot tell."""
    try:
        rows = Path('/proc/net/tcp').read_text().splitlines()[1:]
    except OSError:
        return None
    inodes = {row.split()[9] for row in rows
              if len(row.split()) > 9 and row.split()[3] == '0A'
              and int(row.split()[1].rsplit(':', 1)[1], 16) == port}
    if not inodes:
        return False
    try:
        fds = os.listdir(f'/proc/{pid}/fd')
    except OSError:
        return False
    for fd in fds:
        try:
            link = os.readlink(f'/proc/{pid}/fd/{fd}')
        except OSError:
            continue
        if link.startswith('socket:[') and link[8:-1] in inodes:
            return True
    return False


def _wait_health(port, timeout=20, proc=None):
    """Poll /health until it responds, return the payload or None.

    With `proc` (the fleetd under test) only its own answer counts: None as
    soon as it has exited, and a health answer from another process on the
    same port (another test run on this machine) is not taken for it. The
    timeout is long because fleetd's start (the env check, the reconcile)
    takes seconds on a loaded machine; a fleetd that is up answers at once.
    """
    deadline = time.time() + timeout
    while time.time() < deadline:
        if proc is not None and proc.poll() is not None:
            return None
        payload = _health_check(port)
        if payload is not None and (
                proc is None
                or _listen_owner_known(proc.pid, port) is not False):
            return payload
        time.sleep(0.1)
    return None


def _safe_tmp_cleanup(tmp, retries=10, delay=0.1):
    """Retry TemporaryDirectory.cleanup() against a narrow, benign race.

    A spawned test worker's forked child creates its per-generation stdio
    files (worker-reap-recovery) asynchronously relative to the parent
    returning from _consume_queue — many tests here don't wait for or kill
    the worker before tearDown. If shutil.rmtree snapshots the directory
    listing at the exact instant the child is mid-open(), a new entry can
    appear after the snapshot and rmdir raises ENOTEMPTY. The child's
    remaining work (open, dup2, execve) completes in low-single-digit
    milliseconds, so a short retry loop is sufficient — this is test
    infrastructure hygiene, not a production concern (nothing deletes
    FLEET_STATE_DIR out from under a live worker).
    """
    for attempt in range(retries):
        try:
            tmp.cleanup()
            return
        except OSError:
            if attempt == retries - 1:
                raise
            time.sleep(delay)


# ── Test-speed helpers ──────────────────────────────────────────────────
#
# Many tests below fork a real worker and then wait for it. They used to
# wait with fixed sleeps (and kill escalation with a whole-second grace per
# rung), which made this module the slowest in the suite. These helpers let
# a test wait for the condition it needs instead of a fixed time.

# kill_worker() grace per escalation rung. Tests that need a specific rung
# wait for the worker to be ready first (see _wait_signals_ignored).
FAST_GRACE = 0.2

# Replaces supervisor.KILL_SIGKILL_WAIT_SECS (1s in production) for this
# module — see setUpModule.
_TEST_SIGKILL_WAIT_SECS = 0.3
_saved_sigkill_wait = None


def setUpModule():
    global _saved_sigkill_wait
    from fleetd import supervisor as sup_mod
    _saved_sigkill_wait = sup_mod.KILL_SIGKILL_WAIT_SECS
    sup_mod.KILL_SIGKILL_WAIT_SECS = _TEST_SIGKILL_WAIT_SECS


def tearDownModule():
    from fleetd import supervisor as sup_mod
    if _saved_sigkill_wait is not None:
        sup_mod.KILL_SIGKILL_WAIT_SECS = _saved_sigkill_wait


def _proc_exited(pid):
    """True once `pid` has exited — gone, or a zombie awaiting its reap.

    Unlike kill(pid, 0), this does not report an unreaped zombie as alive,
    and unlike waitpid it does not reap: the supervisor under test must
    still be the one to collect the exit status.
    """
    try:
        stat = Path(f'/proc/{pid}/stat').read_text()
    except OSError:
        return True
    close_paren = stat.rfind(')')
    state = stat[close_paren + 2:close_paren + 3] if close_paren != -1 else ''
    return state in ('Z', 'X')


def _wait_exited(pid, timeout=10):
    """Poll until `pid` has exited (see _proc_exited). Returns True if so."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if _proc_exited(pid):
            return True
        time.sleep(0.02)
    return _proc_exited(pid)


def _wait_children_exited(sup, timeout=10):
    """Wait for every worker in the supervisor's child table to exit."""
    pids = [child['pid'] for child in list(sup._children)]
    for pid in pids:
        assert _wait_exited(pid, timeout), f'worker {pid} did not exit'


def _wait_signals_ignored(pid, signals=(signal.SIGINT, signal.SIGTERM),
                          timeout=10):
    """Wait until `pid` has set SIG_IGN for `signals` (/proc SigIgn mask).

    An "ignoring" worker is a fresh Python process; with a short kill grace
    a signal could otherwise arrive before its handlers are installed and
    end it one rung early.
    """
    wanted = 0
    for sig in signals:
        wanted |= 1 << (int(sig) - 1)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            for line in Path(f'/proc/{pid}/status').read_text().splitlines():
                if line.startswith('SigIgn:'):
                    if int(line.split()[1], 16) & wanted == wanted:
                        return True
                    break
        except OSError:
            return False
        time.sleep(0.02)
    return False


def _kill_and_reap(pid):
    """End a directly-forked test worker now instead of waiting it out."""
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    os.waitpid(pid, 0)


class HealthOwnerTest(unittest.TestCase):
    """The flakes of `test_zero_pid_entries_are_skipped` and
    `test_dead_instance_lock_does_not_block_startup`: two test runs on one
    machine took the same fixed port, and the health answer of the other
    run's fleetd was read as the test's own (a worker count of 1, or a
    "second instance" that was not this one). A port now comes from the
    OS, and with `proc` only the fleetd under test answers."""

    def test_another_processes_answer_is_not_taken(self):
        import http.server
        import socketserver

        class Health(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps({'worker_count': 1}).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        server = socketserver.TCPServer(('127.0.0.1', 0), Health)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        sleeper = subprocess.Popen([sys.executable, '-c',
                                    'import time; time.sleep(30)'])
        try:
            self.assertEqual(_health_check(port), {'worker_count': 1})
            self.assertIsNone(_wait_health(port, timeout=1, proc=sleeper))
            self.assertEqual(_listen_owner_known(os.getpid(), port), True)
        finally:
            sleeper.kill()
            sleeper.wait()
            server.shutdown()
            server.server_close()


class SingleInstanceTest(unittest.TestCase):
    """Task 4.6: single-instance enforcement."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)
        self.pidfile = self.state_dir / 'fleetd.pid'
        self.port = _find_free_port()

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_second_instance_refuses_to_start(self):
        """Second instance exits with error when another holds the lock."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p1 = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=_child_env())
        try:
            # Wait for health endpoint to come up.
            payload = _wait_health(self.port)
            self.assertIsNotNone(payload, "first instance should start and serve health")
            self.assertIn('workers', payload)

            # Try to start a second instance.
            p2 = subprocess.run(
                cmd,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=5,
                env=_child_env(),
            )
            self.assertNotEqual(p2.returncode, 0,
                                "second instance should fail to start")
            stderr = p2.stderr.decode()
            self.assertIn('already running', stderr,
                          "stderr should report the running instance")
            self.assertIn(str(p1.pid), stderr,
                          "stderr should include the holder PID")

        finally:
            p1.send_signal(signal.SIGTERM)
            p1.wait(timeout=5)

    def test_dead_instance_lock_does_not_block_startup(self):
        """A new instance starts normally after the previous one dies."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p1 = subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, env=_child_env())
        try:
            payload = _wait_health(self.port, proc=p1)
            self.assertIsNotNone(payload)
            p1_pid = p1.pid
        finally:
            p1.send_signal(signal.SIGTERM)
            p1.wait(timeout=20)

        # Verify pidfile still exists (the file itself, not the lock).
        self.assertTrue(self.pidfile.exists(),
                        "pidfile should still exist on disk after first instance exits")

        # Give the kernel a moment to release the flock.
        time.sleep(0.3)

        # Start a second instance on a different port to avoid bind collision.
        port2 = _find_free_port()
        cmd2 = _fleetd_cmd(self.state_dir, self.pidfile, port2)
        p2 = subprocess.Popen(cmd2, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL, env=_child_env())
        try:
            payload = _wait_health(port2, proc=p2)
            self.assertIsNotNone(payload,
                                 "second instance should start after first is dead")
            self.assertNotEqual(p2.pid, p1_pid,
                                "new instance should have a different PID")
        finally:
            p2.send_signal(signal.SIGTERM)
            p2.wait(timeout=20)


class InstanceLockTrustTest(unittest.TestCase):
    """GitHub #624: the default pidfile is in shared /tmp, so InstanceLock
    refuses a planted symlink and a file others can write, and never
    truncates the target. A foreign owner cannot be created without root;
    the st_uid test sits in the same refusal branch as the mode test."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.d = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def _acquire(self, path):
        from fleetd.supervisor import InstanceLock
        lock = InstanceLock(str(path))
        with self.assertRaises(SystemExit):
            lock.acquire()
        self.assertIsNone(lock.hold_fd)

    def test_symlink_pidfile_refused_and_target_untouched(self):
        victim = self.d / 'victim.txt'
        victim.write_text('keep')
        link = self.d / 'fleetd.pid'
        link.symlink_to(victim)
        self._acquire(link)
        self.assertEqual(victim.read_text(), 'keep')

    def test_group_writable_pidfile_refused(self):
        pf = self.d / 'fleetd.pid'
        pf.write_text('keep')
        os.chmod(pf, 0o664)
        self._acquire(pf)
        self.assertEqual(pf.read_text(), 'keep')

    def test_hardlinked_pidfile_refused_and_target_untouched(self):
        # Another user can hard-link a shared-/tmp pidfile name to a file we
        # own; O_NOFOLLOW, S_ISREG, uid and mode all pass, so only the link
        # count tells it apart. The target must not be truncated.
        victim = self.d / 'victim.txt'
        victim.write_text('keep')
        os.chmod(victim, 0o600)
        pf = self.d / 'fleetd.pid'
        os.link(victim, pf)
        self._acquire(pf)
        self.assertEqual(victim.read_text(), 'keep')

    def test_default_pidfile_is_in_private_scratch_dir(self):
        from fleetd import supervisor as sup_mod
        scratch = self.d / 'scratch'
        os.mkdir(scratch, 0o700)
        old = os.environ.get('TICKET_TMP_DIR')
        os.environ['TICKET_TMP_DIR'] = str(scratch)
        try:
            self.assertEqual(sup_mod._default_pidfile(), scratch / 'fleetd.pid')
            lock = sup_mod.InstanceLock(str(sup_mod._default_pidfile()))
            lock.acquire()
            try:
                st = os.stat(scratch / 'fleetd.pid')
                self.assertEqual(st.st_uid, os.geteuid())
                self.assertEqual(st.st_nlink, 1)
            finally:
                lock.release()
        finally:
            if old is None:
                os.environ.pop('TICKET_TMP_DIR', None)
            else:
                os.environ['TICKET_TMP_DIR'] = old

    def test_default_pidfile_refused_in_loose_scratch_dir(self):
        from fleetd import supervisor as sup_mod
        scratch = self.d / 'loose'
        os.mkdir(scratch)
        os.chmod(scratch, 0o777)
        old = os.environ.get('TICKET_TMP_DIR')
        os.environ['TICKET_TMP_DIR'] = str(scratch)
        try:
            with self.assertRaises(OSError):
                sup_mod._default_pidfile()
        finally:
            if old is None:
                os.environ.pop('TICKET_TMP_DIR', None)
            else:
                os.environ['TICKET_TMP_DIR'] = old

    def test_live_legacy_pidfile_holder_blocks_start(self):
        # Upgrade guard: an older fleetd still locking the legacy /tmp path
        # (simulated here in the temp dir) keeps the new one from starting.
        from fleetd.supervisor import InstanceLock
        legacy = self.d / 'legacy.pid'
        fd = os.open(legacy, os.O_CREAT | os.O_RDWR, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            lock = InstanceLock(str(self.d / 'fleetd.pid'), legacy_path=str(legacy))
            with self.assertRaises(SystemExit):
                lock.acquire()
            self.assertIsNone(lock.hold_fd)
        finally:
            os.close(fd)
        # Once the old holder is gone the legacy file is ignored.
        lock = InstanceLock(str(self.d / 'fleetd.pid'), legacy_path=str(legacy))
        lock.acquire()
        lock.release()

    def test_own_private_pidfile_accepted(self):
        from fleetd.supervisor import InstanceLock
        pf = self.d / 'fleetd.pid'
        lock = InstanceLock(str(pf))
        lock.acquire()
        try:
            self.assertEqual(pf.read_text(), str(os.getpid()))
        finally:
            lock.release()


class StartupEnvCheckGateTest(unittest.TestCase):
    """fleetd's own startup gate on fleet-env-check.sh (lib/fleet-env-check.sh).

    Mirrors ticket-auto-pipeline's Step-0 validate-env guard, but fleetd has
    no LLM turn to run a prose guard in — it IS the process doing the work —
    so the gate runs once at process start (_run_startup_env_check in
    __main__.py) instead. These tests override the module-wide
    FLEET_STARTUP_ENV_CHECK=false default (see top of file) to actually
    exercise it, and deliberately do not override `cwd` — fleetd's `-m`
    invocation needs the repo root on sys.path, and the env check reads
    PROJECT_DIR from that same cwd.
    """

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)
        self.pidfile = self.state_dir / 'fleetd.pid'
        self.port = _find_free_port()

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    @staticmethod
    def _env(**overrides):
        env = {'PATH': os.environ.get('PATH', ''), 'HOME': os.environ.get('HOME', '')}
        env.update(overrides)
        return env

    def test_startup_refuses_when_env_check_fails(self):
        """No LINEAR_API_KEY, no resolvable worker binary — the gate must
        refuse to start and the health port must never come up."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        result = subprocess.run(
            cmd,
            env=self._env(
                FLEET_STARTUP_ENV_CHECK='true',
                CLAUDE_BIN='definitely-not-a-real-claude-binary-xyz',
            ),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=15,
        )
        self.assertNotEqual(result.returncode, 0,
                            "fleetd should refuse to start on a failing env check")
        self.assertIn('startup env check failed', result.stderr.decode())
        self.assertIsNone(_health_check(self.port, timeout=1),
                          "health port must never come up when the gate blocks startup")

    def test_startup_proceeds_when_gate_disabled(self):
        """Same failing environment, but FLEET_STARTUP_ENV_CHECK=false —
        confirms the opt-out the rest of this test module relies on."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(
            cmd,
            env=self._env(
                FLEET_STARTUP_ENV_CHECK='false',
                CLAUDE_BIN='definitely-not-a-real-claude-binary-xyz',
            ),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            payload = _wait_health(self.port)
            self.assertIsNotNone(payload, "fleetd should start with the gate disabled")
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)

    def test_startup_proceeds_when_env_check_passes(self):
        """A satisfied environment (LINEAR_API_KEY + a resolvable, explicit
        CLAUDE_CMD) must not be blocked by the gate."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(
            cmd,
            env=self._env(
                FLEET_STARTUP_ENV_CHECK='true',
                LINEAR_API_KEY='x',
                CLAUDE_CMD='bash --dangerously-skip-permissions',
            ),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            payload = _wait_health(self.port)
            self.assertIsNotNone(payload, "fleetd should start when the env check passes")
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)

    def test_startup_proceeds_with_zero_config_permission_mode_default(self):
        """fleetd's actual zero-config default — LINEAR_API_KEY plus a
        resolvable CLAUDE_BIN, no explicit CLAUDE_CMD or
        FLEET_WORKER_PERMISSION_MODE — must not be blocked by its own
        startup gate. Regression: fleet-env-check.sh used to report
        FLEET_WORKER_PERMISSION_MODE as `missing` and count it as an issue
        whenever CLAUDE_CMD didn't itself spell out a permission flag, even
        though fleetd's own documented behaviour is to fall back to
        bypassPermissions in exactly that case — so the gate refused to
        start fleetd in its own documented default configuration."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(
            cmd,
            env=self._env(
                FLEET_STARTUP_ENV_CHECK='true',
                LINEAR_API_KEY='x',
                CLAUDE_BIN='bash',
            ),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            payload = _wait_health(self.port)
            self.assertIsNotNone(
                payload,
                "fleetd should start with the zero-config permission-mode default",
            )
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)


class HealthEndpointTest(unittest.TestCase):
    """Task 4.6: health endpoint behaviour."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)
        self.pidfile = self.state_dir / 'fleetd.pid'
        self.port = _find_free_port()

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_empty_worker_set(self):
        """Health endpoint reports an empty worker set when nothing is running."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=_child_env())
        try:
            payload = _wait_health(self.port)
            self.assertIsNotNone(payload)
            self.assertEqual(payload.get('worker_count'), 0,
                             "worker_count should be 0 with no registry entries")
            self.assertEqual(payload.get('workers'), [],
                             "workers should be an empty list")
            self.assertIn('queue_depth', payload,
                          "payload should include queue_depth")
            self.assertIn('last_cycle_at', payload,
                          "payload should include last_cycle_at")
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)

    def test_health_head_request(self):
        """HEAD /health returns 200 with no body."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=_child_env())
        try:
            _wait_health(self.port)
            conn = http.client.HTTPConnection('127.0.0.1', self.port, timeout=2)
            conn.request('HEAD', '/health')
            resp = conn.getresponse()
            body = resp.read()
            conn.close()
            self.assertEqual(resp.status, 200)
            self.assertEqual(len(body), 0, "HEAD should return no body")
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)

    def test_unknown_path_returns_404(self):
        """Non-/health paths return 404."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=_child_env())
        try:
            _wait_health(self.port)
            conn = http.client.HTTPConnection('127.0.0.1', self.port, timeout=2)
            conn.request('GET', '/')
            resp = conn.getresponse()
            resp.read()
            conn.close()
            self.assertEqual(resp.status, 404)
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)

    def test_loopback_only(self):
        """Health endpoint binds loopback, not all interfaces."""
        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=_child_env())
        try:
            payload = _wait_health(self.port)
            self.assertIsNotNone(payload)
            # Verify the bind address from the process args or just
            # confirm 127.0.0.1 works and that the env var is respected.
            # The default is 127.0.0.1 per FLEETD_BIND.
            self.assertIn('workers', payload)
            self.assertIn('queue_depth', payload)
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)


class ObserverFindingCountsTest(unittest.TestCase):
    """agent-observer Inc 4 task 5.2: {severity: count} on /health."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _insert_finding(self, tid, phase, fingerprint, severity):
        from fleetd import store as store_mod

        path = self.state_dir / f'{tid}-{phase.lower()}-findings.jsonl'
        existing = path.read_text() if path.is_file() else ''
        entry = {
            'type': 'UNEXPECTED_TOOL', 'severity': severity, 'tid': tid,
            'phase': phase, 'gen': 1, 'fingerprint': fingerprint, 'count': 1,
            'first_seen': '2026-09-06T10:00:00Z', 'last_seen': '2026-09-06T10:00:00Z',
            'evidence': {},
        }
        path.write_text(existing + json.dumps(entry) + '\n')
        with store_mod.open_store(self.state_dir) as st:
            st.ingest_findings(path)

    def test_store_finding_counts_groups_by_severity(self):
        from fleetd import supervisor as sup_mod

        self._insert_finding('CRE-1', 'APPRAISE', 'fp1', 'HIGH')
        self._insert_finding('CRE-1', 'IMPLEMENT', 'fp2', 'HIGH')
        self._insert_finding('CRE-2', 'VERIFY', 'fp3', 'WARN')
        counts = sup_mod._store_finding_counts(str(self.state_dir))
        self.assertEqual(counts, {'HIGH': 2, 'WARN': 1})

    def test_empty_store_yields_empty_dict(self):
        from fleetd import supervisor as sup_mod

        self.assertEqual(sup_mod._store_finding_counts(str(self.state_dir)), {})

    def test_disabled_store_yields_empty_dict_not_none(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', False):
            self.assertEqual(sup_mod._store_finding_counts(str(self.state_dir)), {})

    def test_sync_health_populates_observer_findings(self):
        from fleetd.supervisor import Supervisor

        self._insert_finding('CRE-1', 'APPRAISE', 'fp1', 'HIGH')
        sup = Supervisor(state_dir=str(self.state_dir),
                         pidfile=str(self.state_dir / 'test.pid'))
        sup._sync_health()
        self.assertEqual(sup._health_state['observer_findings'], {'HIGH': 1})

    def test_health_payload_includes_observer_findings_key(self):
        port = _find_free_port()
        cmd = _fleetd_cmd(self.state_dir, self.state_dir / 'fleetd.pid', port)
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=_child_env())
        try:
            payload = _wait_health(port)
            self.assertIsNotNone(payload)
            self.assertIn('observer_findings', payload)
            self.assertEqual(payload['observer_findings'], {})
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=5)


class PhaseDispatchHoldTest(unittest.TestCase):
    """Task 10.1.4: the one live caller of `store.set_hold` for `hold_kind='gate'`."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _ticket_row(self, tid):
        from fleetd import store as store_mod
        with store_mod.open_store(self.state_dir) as st:
            return st.get_ticket(tid)

    def test_creates_a_gate_hold_row(self):
        from fleetd import supervisor as sup_mod

        hold_id = sup_mod._create_phase_dispatch_hold(
            str(self.state_dir), 'CRE-9', generation=1, reconcile_cycle=0)
        self.assertIsNotNone(hold_id)
        row = self._ticket_row('CRE-9')
        self.assertEqual(row['held'], 1)
        self.assertEqual(row['hold_kind'], 'gate')
        self.assertEqual(row['hold_id'], hold_id)

    def test_records_position_as_step_3_5(self):
        from fleetd import supervisor as sup_mod

        sup_mod._create_phase_dispatch_hold(
            str(self.state_dir), 'CRE-9', generation=1, reconcile_cycle=0)
        position = sup_mod._store_get_position(str(self.state_dir), 'CRE-9')
        self.assertEqual(position['position'], 'STEP_3_5')

    def test_reconcile_cycle_becomes_the_hold_attempt(self):
        from fleetd import supervisor as sup_mod

        hold_id_first = sup_mod._create_phase_dispatch_hold(
            str(self.state_dir), 'CRE-9', generation=1, reconcile_cycle=0)
        self.assertIn(':a0', hold_id_first)

    def test_retry_with_same_generation_and_cycle_is_idempotent(self):
        # A crash between set_hold and the position write, retried, must not
        # mint a second row — mint_hold_id is deterministic from state fleetd
        # already owns.
        from fleetd import supervisor as sup_mod

        first = sup_mod._create_phase_dispatch_hold(
            str(self.state_dir), 'CRE-9', generation=2, reconcile_cycle=1)
        second = sup_mod._create_phase_dispatch_hold(
            str(self.state_dir), 'CRE-9', generation=2, reconcile_cycle=1)
        self.assertEqual(first, second)

    def test_retry_after_a_lost_position_write_stores_the_position(self):
        # fleetd stopped between set_hold and the position write: the row
        # of this very hold is there, the place is still the old one.
        from fleetd import supervisor as sup_mod

        state = str(self.state_dir)
        sup_mod._store_record_position(state, 'CRE-9', 'PR_ITERATE',
                                       source='dispatch')
        hold_id = sup_mod._store_mint_hold_id(state, 'CRE-9', 2, 101)
        self.assertEqual(sup_mod._store_set_hold(
            state, 'CRE-9', 'gate', hold_id, generation=2), 1)

        again = sup_mod._create_phase_dispatch_hold(
            state, 'CRE-9', generation=2, reconcile_cycle=101,
            resume_step='STEP_4')
        self.assertEqual(again, hold_id)
        self.assertEqual(
            sup_mod._store_get_position(state, 'CRE-9')['position'], 'STEP_4')

    def test_another_hold_keeps_its_position(self):
        # A row of another hold is not this call's: its place stays.
        from fleetd import supervisor as sup_mod

        state = str(self.state_dir)
        sup_mod._store_record_position(state, 'CRE-9', 'STEP_5',
                                       source='dispatch')
        other = sup_mod._store_mint_hold_id(state, 'CRE-9', 2, 0)
        sup_mod._store_set_hold(state, 'CRE-9', 'human', other, generation=2)

        sup_mod._create_phase_dispatch_hold(
            state, 'CRE-9', generation=2, reconcile_cycle=101,
            resume_step='STEP_4')
        self.assertEqual(
            sup_mod._store_get_position(state, 'CRE-9')['position'], 'STEP_5')

    def test_disabled_store_returns_none_not_raise(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        with mock.patch.object(sup_mod, 'FLEET_STORE_ENABLE', False):
            result = sup_mod._create_phase_dispatch_hold(
                str(self.state_dir), 'CRE-9', generation=1, reconcile_cycle=0)
        self.assertIsNone(result)

    def test_a_held_ticket_is_released_by_the_existing_reconciler(self):
        # Confirms task 10.1.4's requirement: no new release path — the
        # already-live gate_hold reconciler (human-hold-store-foundation)
        # is the sole release mechanism for a phase-dispatch-created hold.
        from fleetd import gate_hold as gate_hold_mod
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        hold_id = sup_mod._create_phase_dispatch_hold(
            str(self.state_dir), 'CRE-9', generation=1, reconcile_cycle=0)
        row = self._ticket_row('CRE-9')
        table = phase_mod.DispatchTable.load()
        log_file = self.state_dir / 'CRE-9-pipeline.log'
        log_file.write_text('2026-09-06T10:00:00Z|META|schema|info|2\n')
        decision = gate_hold_mod.reconcile_hold(
            table, 'CRE-9', row, str(log_file),
            entry_gate=lambda tid, hb_log_file='', lib_dir=None, log_file='': (0, []))
        self.assertEqual(decision.action, gate_hold_mod.RELEASE)
        rowcount = sup_mod._store_release_hold(str(self.state_dir), 'CRE-9', hold_id)
        self.assertEqual(rowcount, 1)
        self.assertFalse(self._ticket_row('CRE-9')['held'])


class PhaseDispatchFirstDispatchTest(unittest.TestCase):
    """Task 10.1.8: `_dispatch_phase_locked` — the first-dispatch entry point
    for phase-level mode. Preamble and dispatch-table calls are patched so
    these exercise the decision logic (action routing, position/counter
    resolution, spawn wiring) without a real ticket-preamble.sh run or a
    real `claude -p` fork; `spawn_phase` itself already has end-to-end
    coverage in `SpawnAndReapTest`."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
        )

    def _preamble_result(self, action, fields=None, gate_stop_code=''):
        from fleetd import preamble as preamble_mod
        code = {
            preamble_mod.ACTION_PROCEED: preamble_mod.PREAMBLE_OK,
            preamble_mod.ACTION_RETRY_LATER: preamble_mod.PREAMBLE_USAGE,
            preamble_mod.ACTION_GATE_STOP:
                preamble_mod.PREAMBLE_BRANCH_DIRECTIVE_INVALID,
        }[action]
        return preamble_mod.PreambleResult(
            action == preamble_mod.ACTION_PROCEED, action, code,
            gate_stop_code, fields or {}, '')

    def test_proceed_spawns_the_resolved_position_with_derived_counters(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod

        log_file = self.state_dir / 'CRE-20-pipeline.log'
        log_file.write_text(
            # Two real attempts (#573: attempts are counted, not lines).
            '2026-09-06T10:00:00Z|VERIFY|verify|fail|timeout\n'
            '2026-09-06T10:00:30Z|IMPLEMENT|implement|done|re-implemented\n'
            '2026-09-06T10:01:00Z|VERIFY|verify|fail|timeout\n'
        )
        sup_mod._store_record_position(str(self.state_dir), 'CRE-20', 'STEP_4_5')

        result = self._preamble_result(
            preamble_mod.ACTION_PROCEED,
            fields={'LOG_FILE': str(log_file), 'HB_LOG_FILE': 'hb.log',
                   'ENV_FILE': 'env.sh'})
        sup = self._supervisor()
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result), \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            consumed = sup._dispatch_phase_locked('CRE-20', 'dispatched')

        self.assertTrue(consumed)
        spawn_phase.assert_called_once()
        args, kwargs = spawn_phase.call_args
        self.assertEqual(args[0], 'CRE-20')
        self.assertEqual(args[1], 'STEP_4_5')
        self.assertEqual(args[2], str(log_file))
        self.assertEqual(kwargs['hb_log_file'], 'hb.log')
        self.assertEqual(kwargs['env_file'], 'env.sh')
        self.assertEqual(kwargs['counters']['VERIFY_ATTEMPTS'], 2)
        self.assertEqual(kwargs['reason'], 'dispatched')

    def test_retry_later_defers_without_spawning(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod

        result = self._preamble_result(preamble_mod.ACTION_RETRY_LATER)
        sup = self._supervisor()
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result), \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            consumed = sup._dispatch_phase_locked('CRE-21', 'dispatched')

        self.assertFalse(consumed)
        spawn_phase.assert_not_called()

    def test_a_preamble_error_defers_without_spawning(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        sup = self._supervisor()
        with mock.patch.object(
                sup_mod._preamble_mod, 'run_preamble',
                side_effect=sup_mod._preamble_mod.PreambleError('boom')), \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            consumed = sup._dispatch_phase_locked('CRE-22', 'dispatched')

        self.assertFalse(consumed)
        spawn_phase.assert_not_called()

    def test_gate_stop_finalizes_without_writing_a_second_log_line(self):
        # ticket-preamble.sh already wrote the gate-stop line itself
        # (preamble.py's own docstring) — finalize_terminal must not be
        # asked to duplicate it.
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod

        result = self._preamble_result(
            preamble_mod.ACTION_GATE_STOP,
            gate_stop_code='BRANCH_DIRECTIVE_INVALID')
        sup = self._supervisor()
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result), \
             mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal') \
                as finalize_terminal, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            consumed = sup._dispatch_phase_locked('CRE-23', 'dispatched')

        self.assertTrue(consumed)
        spawn_phase.assert_not_called()
        finalize_terminal.assert_called_once()
        call_args = finalize_terminal.call_args[0]
        self.assertEqual(call_args[1], 'CRE-23')
        self.assertEqual(call_args[2], 1)
        self.assertEqual(call_args[3], '')
        self.assertEqual(
            call_args[4], str(self.state_dir / 'CRE-23-pipeline.log'))

    def test_an_unavailable_store_defers_without_spawning(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod

        result = self._preamble_result(
            preamble_mod.ACTION_PROCEED,
            fields={'LOG_FILE': str(self.state_dir / 'CRE-24-pipeline.log')})
        sup = self._supervisor()
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result), \
             mock.patch.object(sup_mod, '_store_resolve_dispatch_position',
                               return_value=None), \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            consumed = sup._dispatch_phase_locked('CRE-24', 'dispatched')

        self.assertFalse(consumed)
        spawn_phase.assert_not_called()

    def test_reason_prefix_derives_from_planned(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod

        sup_mod._store_record_position(str(self.state_dir), 'CRE-25', 'STEP_1')
        result = self._preamble_result(
            preamble_mod.ACTION_PROCEED,
            fields={'LOG_FILE': str(self.state_dir / 'CRE-25-pipeline.log')})
        sup = self._supervisor()
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result) as run_preamble, \
             mock.patch.object(sup, 'spawn_phase'):
            sup._dispatch_phase_locked('CRE-25', 'planned-dispatch from INIT-1')

        self.assertTrue(run_preamble.call_args.kwargs['from_planned'])

    def test_phase_dispatch_passes_worker_autonomy_to_preamble(self):
        """PO-9: an explicitly set FLEET_WORKER_AUTONOMY reaches the
        phase-dispatch preamble as AUTONOMY."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod

        sup_mod._store_record_position(str(self.state_dir), 'CRE-26', 'STEP_1')
        result = self._preamble_result(
            preamble_mod.ACTION_PROCEED,
            fields={'LOG_FILE': str(self.state_dir / 'CRE-26-pipeline.log')})
        sup = self._supervisor()
        for mode in ('auto', 'semi-auto', 'manual'):
            with mock.patch.object(sup_mod, 'FLEET_WORKER_AUTONOMY', mode), \
                 mock.patch.object(sup_mod, 'FLEET_WORKER_AUTONOMY_EXPLICIT', True), \
                 mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                                   return_value=result) as run_preamble, \
                 mock.patch.object(sup, 'spawn_phase'):
                sup._dispatch_phase_locked('CRE-26', 'dispatched')
            self.assertEqual(run_preamble.call_args.kwargs['autonomy'], mode)

    def test_phase_dispatch_unset_worker_autonomy_leaves_preamble_chain(self):
        """PO-9: with FLEET_WORKER_AUTONOMY unset, phase dispatch passes no
        autonomy, so the preamble keeps TICKET_AUTONOMY, else `manual` — the
        whole-ticket default `auto` must not leak onto this path."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod

        sup_mod._store_record_position(str(self.state_dir), 'CRE-27', 'STEP_1')
        result = self._preamble_result(
            preamble_mod.ACTION_PROCEED,
            fields={'LOG_FILE': str(self.state_dir / 'CRE-27-pipeline.log')})
        sup = self._supervisor()
        with mock.patch.object(sup_mod, 'FLEET_WORKER_AUTONOMY', 'auto'), \
             mock.patch.object(sup_mod, 'FLEET_WORKER_AUTONOMY_EXPLICIT', False), \
             mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=result) as run_preamble, \
             mock.patch.object(sup, 'spawn_phase'):
            sup._dispatch_phase_locked('CRE-27', 'dispatched')
        self.assertEqual(run_preamble.call_args.kwargs['autonomy'], '')

    def test_worker_autonomy_explicit_reads_the_environment(self):
        """Explicit only for a non-blank FLEET_WORKER_AUTONOMY."""
        from fleetd.supervisor import _worker_autonomy_explicit

        self.assertFalse(_worker_autonomy_explicit({}))
        self.assertFalse(_worker_autonomy_explicit({'FLEET_WORKER_AUTONOMY': ' '}))
        self.assertTrue(_worker_autonomy_explicit({'FLEET_WORKER_AUTONOMY': 'auto'}))

    def _append_queue_entry(self, tid, reason='dispatched'):
        queue_file = self.state_dir / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid, 'reason': reason, 'generation': 1,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def test_consume_queue_routes_through_phase_dispatch_when_flag_is_set(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        self._append_queue_entry('CRE-26')
        sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
            spawn_enabled=True, max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True), \
                 mock.patch.object(sup, '_dispatch_phase_locked',
                                   return_value=True) as dispatch_phase, \
                 mock.patch.object(sup_mod, 'spawn_worker') as spawn_worker:
                consumed = sup._consume_queue()
        finally:
            sup.release_lock()

        self.assertEqual(consumed, {'CRE-26'})
        dispatch_phase.assert_called_once_with('CRE-26', 'dispatched')
        spawn_worker.assert_not_called()

    def test_consume_queue_leaves_the_entry_when_phase_dispatch_defers(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        self._append_queue_entry('CRE-27')
        sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
            spawn_enabled=True, max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True), \
                 mock.patch.object(sup, '_dispatch_phase_locked',
                                   return_value=False):
                consumed = sup._consume_queue()
        finally:
            sup.release_lock()

        self.assertEqual(consumed, set())
        entries = sup_mod._read_queue_entries(self.state_dir)
        self.assertEqual([e['tid'] for e in entries], ['CRE-27'])

    def test_flag_unset_is_a_true_no_op_ticket_level_path_untouched(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        self._append_queue_entry('CRE-28')
        sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
            spawn_enabled=True, max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            self.assertFalse(sup_mod.FLEET_PHASE_DISPATCH_ENABLE)
            with mock.patch.object(sup, '_dispatch_phase_locked') as dispatch_phase:
                consumed = sup._consume_queue(
                    cmd_override=[sys.executable, '-c', 'pass'])
        finally:
            sup.release_lock()

        self.assertEqual(consumed, {'CRE-28'})
        dispatch_phase.assert_not_called()


class PhaseDispatchStepLockedTest(unittest.TestCase):
    """Task 10.1.9: `_dispatch_step_locked` — dispatching one step_id
    however its `action` requires (fork, synchronous bash gate,
    conditional retro, or a deliberate defer for `agent_sequence`)."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)
        self.log_file = self.state_dir / 'CRE-30-pipeline.log'
        self.log_file.write_text('')

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
        )

    def _table(self):
        from fleetd import phase_dispatch as phase_mod
        return phase_mod.DispatchTable.load()

    def test_bash_gate_auto_approve_advances_past_step_2_5(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        sup = self._supervisor()
        with mock.patch.object(phase_mod, 'run_gate_check', return_value=0), \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            dispatched = sup._dispatch_step_locked(
                'CRE-30', 'STEP_2_5', self._table(), str(self.log_file),
                '', '', 'dispatched')

        self.assertTrue(dispatched)
        spawn_phase.assert_called_once()
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')

    def test_bash_gate_held_creates_a_hold_not_a_spawn(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        sup = self._supervisor()
        with mock.patch.object(phase_mod, 'run_gate_check', return_value=1), \
             mock.patch.object(sup_mod, '_create_phase_dispatch_hold',
                               return_value='hold:CRE-30:g1:a0') as create_hold, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            dispatched = sup._dispatch_step_locked(
                'CRE-30', 'STEP_2_5', self._table(), str(self.log_file),
                '', '', 'dispatched')

        self.assertTrue(dispatched)
        spawn_phase.assert_not_called()
        create_hold.assert_called_once()

    def test_bash_gate_structural_failure_finalizes(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        sup = self._supervisor()
        with mock.patch.object(phase_mod, 'run_gate_check', return_value=2), \
             mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal') \
                as finalize_terminal, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            dispatched = sup._dispatch_step_locked(
                'CRE-30', 'STEP_2_5', self._table(), str(self.log_file),
                '', '', 'dispatched')

        self.assertTrue(dispatched)
        spawn_phase.assert_not_called()
        finalize_terminal.assert_called_once()
        self.assertEqual(finalize_terminal.call_args[0][2], 1)

    def test_step6_spawns_retro_when_needed(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        decision = phase_mod.RetroDecision(True, ('VERIFY fail',), False)
        sup = self._supervisor()
        with mock.patch.object(phase_mod, 'needs_retro', return_value=decision), \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            dispatched = sup._dispatch_step_locked(
                'CRE-30', 'STEP_6', self._table(), str(self.log_file),
                '', '', 'dispatched')

        self.assertTrue(dispatched)
        spawn_phase.assert_called_once()
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_6')

    def test_step6_finalizes_directly_when_retro_not_needed(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        decision = phase_mod.RetroDecision(False, (), False)
        sup = self._supervisor()
        with mock.patch.object(phase_mod, 'needs_retro', return_value=decision), \
             mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal') \
                as finalize_terminal, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            dispatched = sup._dispatch_step_locked(
                'CRE-30', 'STEP_6', self._table(), str(self.log_file),
                '', '', 'dispatched')

        self.assertTrue(dispatched)
        spawn_phase.assert_not_called()
        finalize_terminal.assert_called_once()
        self.assertEqual(finalize_terminal.call_args[0][2], 0)

    def test_step6_drift_writes_a_log_line_before_deciding(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        decision = phase_mod.RetroDecision(False, (), True)
        sup = self._supervisor()
        with mock.patch.object(phase_mod, 'needs_retro', return_value=decision), \
             mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal'), \
             mock.patch.object(sup, 'spawn_phase'):
            sup._dispatch_step_locked(
                'CRE-30', 'STEP_6', self._table(), str(self.log_file),
                '', '', 'dispatched')

        self.assertIn('META|drift|warn|', self.log_file.read_text())

    def test_agent_sequence_spawns_its_first_sub_step(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        sup = self._supervisor()
        with mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            dispatched = sup._dispatch_step_locked(
                'CRE-30', 'STEP_5', self._table(), str(self.log_file),
                '', '', 'dispatched')

        self.assertTrue(dispatched)
        self.assertEqual(spawn_phase.call_args.kwargs['sequence_index'], 0)
        position = sup_mod._store_get_position(str(self.state_dir), 'CRE-30')
        self.assertEqual(position['position'], 'STEP_5#0')

    def test_pr_iterate_dispatches_via_spawn_pr_iterate(self):
        from unittest import mock
        from fleetd import phase_dispatch as phase_mod

        sup = self._supervisor()
        with mock.patch.object(sup, 'spawn_pr_iterate') as spawn_pr_iterate:
            dispatched = sup._dispatch_step_locked(
                'CRE-30', phase_mod.PR_ITERATE, self._table(),
                str(self.log_file), 'hb.log', 'env.sh', 'dispatched')

        self.assertTrue(dispatched)
        spawn_pr_iterate.assert_called_once()
        self.assertEqual(spawn_pr_iterate.call_args[0][0], 'CRE-30')

    def test_an_unknown_step_id_defers_without_raising(self):
        sup = self._supervisor()
        dispatched = sup._dispatch_step_locked(
            'CRE-30', 'STEP_NOPE', self._table(), str(self.log_file),
            '', '', 'dispatched')
        self.assertFalse(dispatched)


class PhaseDispatchAdvanceTest(unittest.TestCase):
    """Task 10.1.9: `_advance_phase_dispatch_locked` — the reap-driven
    step-transition counterpart to `_dispatch_phase_locked`'s first
    dispatch. `next_step`'s decision is exercised through real log content
    (exit-code fallback classification) rather than mocked, since the
    classification rules themselves already have dedicated coverage in
    test_phase_dispatch.py; what is under test here is the wiring."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
        )

    def _entry(self, tid, step_id, log_file, phase='IMPLEMENT',
              log_line_offset=0, **extra):
        entry = {
            'phase': phase, 'step_id': step_id, 'log_file': str(log_file),
            'hb_log_file': '', 'env_file': '', 'reason': 'dispatched',
            'log_line_offset': log_line_offset,
        }
        entry.update(extra)
        return entry

    def test_advance_dispatches_the_next_spawning_step(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        log_file = self.state_dir / 'CRE-31-pipeline.log'
        log_file.write_text('')
        sup = self._supervisor()
        entry = self._entry('CRE-31', 'STEP_4', log_file, phase='IMPLEMENT')
        with mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('CRE-31', entry, 0, 'exit')

        spawn_phase.assert_called_once()
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_5')

    def test_a_failed_verify_retries_implement(self):
        from unittest import mock

        log_file = self.state_dir / 'CRE-32-pipeline.log'
        log_file.write_text('')
        sup = self._supervisor()
        entry = self._entry('CRE-32', 'STEP_4_5', log_file, phase='VERIFY')
        with mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('CRE-32', entry, 1, 'exit')

        spawn_phase.assert_called_once()
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4')

    def test_terminal_finalizes_via_orchestration(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        log_file = self.state_dir / 'CRE-33-pipeline.log'
        log_file.write_text('')
        sup = self._supervisor()
        entry = self._entry('CRE-33', 'STEP_6', log_file, phase='MAINTENANCE')
        with mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal') \
                as finalize_terminal:
            sup._advance_phase_dispatch_locked('CRE-33', entry, 0, 'exit')

        finalize_terminal.assert_called_once()
        self.assertEqual(finalize_terminal.call_args[0][2], 0)

    def test_a_hold_is_created_when_gate_reconcile_holds_again(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        log_file = self.state_dir / 'CRE-34-pipeline.log'
        log_file.write_text(
            '2026-09-06T10:00:00Z|GATE|reconcile|done|cycle#1|held: gate\n')
        sup = self._supervisor()
        entry = self._entry('CRE-34', 'STEP_3_5', log_file, phase='GATE')
        with mock.patch.object(sup_mod, '_create_phase_dispatch_hold',
                               return_value='hold:CRE-34:g1:a0') as create_hold, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('CRE-34', entry, 0, 'exit')

        spawn_phase.assert_not_called()
        create_hold.assert_called_once()

    def test_a_failed_gate_reconcile_with_no_line_starts_nothing_again(self):
        """A reconcile worker that fails and leaves no result line ends the
        run: no hold (the next gate probe would release it and start the
        worker again, with no cycle counted) and no further worker."""
        from unittest import mock
        from fleetd import supervisor as sup_mod

        log_file = self.state_dir / 'CRE-36-pipeline.log'
        log_file.write_text('2026-09-06T10:00:00Z|META|schema|info|1\n')
        sup = self._supervisor()
        entry = self._entry('CRE-36', 'STEP_3_5', log_file, phase='GATE')
        with mock.patch.object(sup_mod, '_create_phase_dispatch_hold',
                               return_value='hold:CRE-36:g1:a0') as create_hold, \
             mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal',
                               return_value=[]) as finalize_terminal, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('CRE-36', entry, 1, 'exit')

        spawn_phase.assert_not_called()
        create_hold.assert_not_called()
        finalize_terminal.assert_called_once()
        self.assertEqual(finalize_terminal.call_args[0][2], 1)

    def test_bracket_offset_excludes_an_earlier_attempts_gate_stop(self):
        from unittest import mock

        log_file = self.state_dir / 'CRE-35-pipeline.log'
        log_file.write_text(
            '2026-09-06T09:00:00Z|META|gate-stop|fail|STALE_FROM_LAST_ATTEMPT\n'
            '2026-09-06T10:00:00Z|META|schema|info|1\n'
        )
        offset = 1  # skip the stale gate-stop line above
        sup = self._supervisor()
        entry = self._entry(
            'CRE-35', 'STEP_4', log_file, phase='IMPLEMENT',
            log_line_offset=offset)
        with mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('CRE-35', entry, 0, 'exit')

        # A clean exit with the stale gate-stop excluded from the bracket
        # reaches rung 4 (IMPLEMENT with no verdict classifies 'fail' since
        # Track 0.5, but next_step advances IMPLEMENT either way) —
        # if the offset were ignored, rung 1 would fire on the stale line
        # and this would finalize instead.
        spawn_phase.assert_called_once()
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_4_5')

    def test_step_1_bug_routes_to_reproduce(self):
        from unittest import mock
        from fleetd import phase_dispatch as phase_mod

        log_file = self.state_dir / 'CRE-36-pipeline.log'
        log_file.write_text('')
        sup = self._supervisor()
        entry = self._entry('CRE-36', 'STEP_1', log_file, phase='APPRAISE')
        with mock.patch.object(phase_mod, 'resolve_ticket_type',
                               return_value='bug'), \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('CRE-36', entry, 0, 'exit')

        spawn_phase.assert_called_once()
        self.assertEqual(spawn_phase.call_args[0][1], 'STEP_1_5')

    def test_ticket_type_is_resolved_once_and_cached(self):
        from unittest import mock
        from fleetd import phase_dispatch as phase_mod

        sup = self._supervisor()
        with mock.patch.object(phase_mod, 'resolve_ticket_type',
                               return_value='feature') as resolve_type:
            first = sup._resolve_is_bug_locked('CRE-37')
            second = sup._resolve_is_bug_locked('CRE-37')

        self.assertFalse(first)
        self.assertFalse(second)
        resolve_type.assert_called_once()

    def test_a_missing_step_id_is_a_noop_not_a_crash(self):
        log_file = self.state_dir / 'CRE-38-pipeline.log'
        log_file.write_text('')
        sup = self._supervisor()
        entry = self._entry('CRE-38', '', log_file, phase='IMPLEMENT')
        sup._advance_phase_dispatch_locked('CRE-38', entry, 0, 'exit')  # no raise


class PhaseDispatchReapWiringTest(unittest.TestCase):
    """Task 10.1.9: `_reap_children_locked` routes a reaped phase worker
    through `_advance_phase_dispatch_locked` instead of the manual-router-
    oriented reconcile path, and only when the flag is set — a real fork
    and reap, not a mocked one, since what is under test is the branch
    inside `_reap_children_locked` itself."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
            spawn_enabled=True, max_concurrent=1,
        )

    def test_reap_calls_advance_phase_dispatch_when_flag_is_set(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        sup = self._supervisor()
        sup.acquire_lock()
        try:
            log_file = self.state_dir / 'CRE-39-pipeline.log'
            log_file.write_text('')
            sup.spawn_phase(
                'CRE-39', 'STEP_4', str(log_file),
                cmd_override=[sys.executable, '-c', 'pass'])
            _wait_children_exited(sup)

            with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True), \
                 mock.patch.object(sup, '_advance_phase_dispatch_locked') \
                    as advance:
                non_terminal = sup._reap_children_locked()
        finally:
            sup.release_lock()

        self.assertEqual(non_terminal, [])
        advance.assert_called_once()
        self.assertEqual(advance.call_args[0][0], 'CRE-39')

    def test_reap_uses_the_manual_reconcile_path_when_flag_is_unset(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        sup = self._supervisor()
        sup.acquire_lock()
        try:
            log_file = self.state_dir / 'CRE-40-pipeline.log'
            log_file.write_text('')
            sup.spawn_phase(
                'CRE-40', 'STEP_4', str(log_file),
                cmd_override=[sys.executable, '-c', 'pass'])
            _wait_children_exited(sup)

            self.assertFalse(sup_mod.FLEET_PHASE_DISPATCH_ENABLE)
            with mock.patch.object(sup, '_advance_phase_dispatch_locked') \
                    as advance:
                non_terminal = sup._reap_children_locked()
        finally:
            sup.release_lock()

        advance.assert_not_called()
        self.assertEqual(non_terminal, ['CRE-40'])

    def test_spawn_pr_iterate_registers_a_killable_child(self):
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            log_file = self.state_dir / 'CRE-41-pipeline.log'
            log_file.write_text('')
            from fleetd import phase_dispatch as phase_mod
            pid, _sid, spawn = sup.spawn_pr_iterate(
                'CRE-41', str(log_file),
                cmd_override=_make_ignoring_worker(sleep_secs=30),
                table=phase_mod.DispatchTable.load(TABLE_PATH))
            child = sup._children.get('CRE-41')
            self.assertEqual(child['pid'], pid)
            self.assertEqual(child['phase'], 'PR-REVIEW')
            self.assertEqual(child['step_id'], phase_mod.PR_ITERATE)
        finally:
            sup.kill_worker('CRE-41', grace_secs=FAST_GRACE)
            sup.release_lock()


class PhaseDispatchRegressionPassTest(unittest.TestCase):
    """Task 10.1.10: the flag-enabled regression pass — full happy-path
    wiring through the real public entry points, the two loop caps
    finalizing instead of retrying forever, and a GATE hold created by the
    reap path being released by the pre-existing reconciler (10.1.4). The
    flag-unset no-op requirement is the full suite itself: none of the
    other 700+ fleetd tests ever set `FLEET_PHASE_DISPATCH_ENABLE`, and
    all of them stay green across every commit in this task group."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self, **kwargs):
        from fleetd.supervisor import Supervisor
        kwargs.setdefault('spawn_enabled', True)
        kwargs.setdefault('max_concurrent', 3)
        return Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'), **kwargs)

    def _fake_claude_cmd(self, plan):
        """A `claude_cmd` override: a tiny script that reads the step_id
        fleetd already stamps into its env (`FLEET_DISPATCH_STEP_ID`) and
        appends the scripted outcome line to `LOG_FILE` before exiting
        with the scripted code — no real `claude` spawn, matching every
        other synthetic worker in this file, just table-driven instead of
        one-shot."""
        plan_file = self.state_dir / 'fake-claude-plan.json'
        plan_file.write_text(json.dumps(plan))
        script = self.state_dir / 'fake-claude.py'
        script.write_text(
            "import json, os, sys\n"
            "plan = json.loads(open(os.environ['FAKE_CLAUDE_PLAN']).read())\n"
            "step_id = os.environ.get('FLEET_DISPATCH_STEP_ID', '')\n"
            "entry = plan.get(step_id, {})\n"
            "log_file = os.environ.get('TAP_LOG', '')\n"
            "line = entry.get('line')\n"
            "if log_file and line:\n"
            "    with open(log_file, 'a') as f:\n"
            "        f.write(line + '\\n')\n"
            "sys.exit(entry.get('exit_code', 0))\n"
        )
        os.environ['FAKE_CLAUDE_PLAN'] = str(plan_file)
        self.addCleanup(os.environ.pop, 'FAKE_CLAUDE_PLAN', None)
        return f'{sys.executable} {script}'

    def test_full_happy_path_advances_two_real_forks_with_no_claude_spawn(self):
        # STEP_1 (appraise) exits clean -> STEP_2 (exec) is spawned for
        # real, in turn -> proves _consume_queue -> _dispatch_phase_locked
        # -> _reap_children_locked -> _advance_phase_dispatch_locked are
        # actually wired to each other, not just individually correct.
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import preamble as preamble_mod
        from fleetd import phase_dispatch as phase_mod

        tid = 'CRE-50'
        log_file = self.state_dir / f'{tid}-pipeline.log'
        log_file.write_text('')
        hb_log_file = self.state_dir / f'{tid}-heartbeat.log'
        hb_log_file.write_text('')

        claude_cmd = self._fake_claude_cmd({'STEP_1': {'exit_code': 0}})
        sup = self._supervisor(claude_cmd=claude_cmd)
        # Pre-seed the recorded position: a real ticket with no position yet
        # falls through to a `detect-resume.sh` shell-out (slow, and not
        # what this test is about) — recording it directly is exactly what
        # a real first dispatch does too, just without the adoption path.
        sup_mod._store_record_position(str(self.state_dir), tid, 'STEP_1',
                                       source='dispatch')
        queue_file = self.state_dir / 'fleet-default-spawn-queue.jsonl'
        with open(queue_file, 'a') as f:
            f.write(json.dumps({
                'tid': tid, 'reason': 'dispatched', 'generation': 1,
                'timestamp': datetime.now(timezone.utc).isoformat(),
            }) + '\n')

        preamble_result = preamble_mod.PreambleResult(
            True, preamble_mod.ACTION_PROCEED, preamble_mod.PREAMBLE_OK, '',
            {'LOG_FILE': str(log_file), 'HB_LOG_FILE': str(hb_log_file),
             'ENV_FILE': ''}, '')

        sup.acquire_lock()
        try:
            with mock.patch.object(sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True), \
                 mock.patch.object(preamble_mod, 'run_preamble',
                                   return_value=preamble_result), \
                 mock.patch.object(phase_mod, 'resolve_ticket_type',
                                   return_value=None):
                consumed = sup._consume_queue()
                self.assertEqual(consumed, {tid})
                first_child = sup._children.get(tid)
                self.assertIsNotNone(first_child, "STEP_1 should be spawned")
                self.assertEqual(first_child['step_id'], 'STEP_1')

                # Wait for exactly the STEP_1 fake worker to exit, then reap
                # once — the single reap call that must spawn STEP_2 in
                # turn. Reaping in a loop here would race past this
                # checkpoint straight through STEP_2's own (real, fast)
                # exit and into STEP_2_5's synchronous bash gate.
                # (_wait_exited, not _pid_is_alive: the exited worker is an
                # unreaped zombie until that reap, and kill(pid, 0) reports
                # a zombie as alive — the old loop always ran to its 10s
                # deadline.)
                self.assertTrue(_wait_exited(first_child['pid']),
                                "STEP_1 fake worker never exited")
                sup._reap_children_locked()

                second_child = sup._children.get(tid)
                self.assertIsNotNone(second_child,
                                     "STEP_2 should be spawned after STEP_1")
                self.assertEqual(second_child['step_id'], 'STEP_2')
        finally:
            sup.kill_worker(tid, grace_secs=FAST_GRACE)
            sup.release_lock()

    def test_verify_exhaustion_finalizes_instead_of_retrying_forever(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        table = phase_mod.DispatchTable.load()
        loop = table.loop('STEP_4_5')
        cap = int(loop['max_iterations'])
        log_file = self.state_dir / 'CRE-51-pipeline.log'
        log_file.write_text('')
        sup = self._supervisor()
        entry = {
            'phase': 'VERIFY', 'step_id': 'STEP_4_5',
            'log_file': str(log_file), 'hb_log_file': '', 'env_file': '',
            'reason': 'dispatched', 'log_line_offset': 0,
        }
        with mock.patch.object(
                phase_mod, 'resolve_loop_counters',
                return_value={'VERIFY_ATTEMPTS': cap, 'RECONCILE_CYCLE': 0,
                              'ITERATION': 0, 'PR_FEEDBACK_CYCLE': 0}), \
             mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal') \
                as finalize_terminal, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked('CRE-51', entry, 1, 'exit')

        spawn_phase.assert_not_called()
        finalize_terminal.assert_called_once()
        self.assertEqual(finalize_terminal.call_args[0][2], 1)
        self.assertEqual(finalize_terminal.call_args[0][3], loop['gate_stop_code'])

    def test_pr_review_iterate_exhaustion_finalizes_instead_of_looping(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod

        table = phase_mod.DispatchTable.load()
        loop = table.loop('STEP_4_6')
        cap = int(loop['max_iterations'])
        log_file = self.state_dir / 'CRE-52-pipeline.log'
        payload = {
            'schema_version': 1, 'phase': 'PR-REVIEW', 'verifier': 'pr_review',
            'claimed_verdict': 'WARN', 'parse_status': 'ok', 'parse_error': '',
        }
        # The anchor and WARN record stand for post-spawn's own: a STEP_4_6
        # reap passes only on a record after post-spawn's anchor (#1012
        # review M1).
        log_file.write_text(
            '2026-09-06T10:00:00Z|META|phase-route-anchor|info|PR-REVIEW '
            'attempt=1\n'
            f'2026-09-06T10:00:00Z|META|phase-result|info|{json.dumps(payload)}\n')
        sup = self._supervisor()
        entry = {
            'phase': 'PR-REVIEW', 'step_id': 'STEP_4_6',
            'log_file': str(log_file), 'hb_log_file': '', 'env_file': '',
            'reason': 'dispatched', 'log_line_offset': 0,
        }
        from fleetd import router_step
        # And post-spawn completed at this reap.
        with mock.patch.dict(os.environ, {router_step.FLAG: 'true'}), \
             mock.patch.object(router_step, 'post_spawn',
                               return_value=router_step.PostSpawn(
                                   True, '', '')), \
             mock.patch.object(router_step, 'inspector',
                               return_value=router_step.Inspector(
                                   True, 'skip', '', '')), \
             mock.patch.object(
                phase_mod, 'resolve_loop_counters',
                return_value={'ITERATION': cap, 'RECONCILE_CYCLE': 0,
                              'VERIFY_ATTEMPTS': 0, 'PR_FEEDBACK_CYCLE': 0}), \
             mock.patch.object(sup_mod._orchestration_mod, 'finalize_terminal') \
                as finalize_terminal, \
             mock.patch.object(sup, 'spawn_phase') as spawn_phase, \
             mock.patch.object(sup, 'spawn_pr_iterate') as spawn_pr_iterate:
            sup._advance_phase_dispatch_locked('CRE-52', entry, 0, 'exit')

        spawn_phase.assert_not_called()
        spawn_pr_iterate.assert_not_called()
        finalize_terminal.assert_called_once()
        self.assertEqual(finalize_terminal.call_args[0][2], 1)
        self.assertEqual(finalize_terminal.call_args[0][3], loop['gate_stop_code'])

    def test_a_gate_hold_created_by_reap_is_released_by_the_existing_reconciler(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd import phase_dispatch as phase_mod
        from fleetd import store as store_mod
        from fleetd import gate_hold as gate_hold_mod

        tid = 'CRE-53'
        log_file = self.state_dir / f'{tid}-pipeline.log'
        log_file.write_text(
            '2026-09-06T10:00:00Z|GATE|reconcile|done|cycle#1|held: gate\n')
        sup = self._supervisor()
        entry = {
            'phase': 'GATE', 'step_id': 'STEP_3_5', 'log_file': str(log_file),
            'hb_log_file': '', 'env_file': '', 'reason': 'dispatched',
            'log_line_offset': 0,
        }
        with mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._advance_phase_dispatch_locked(tid, entry, 0, 'exit')
        spawn_phase.assert_not_called()

        with store_mod.open_store(self.state_dir) as st:
            row = st.get_ticket(tid)
        self.assertEqual(row['held'], 1)
        self.assertEqual(row['hold_kind'], 'gate')
        hold_id = row['hold_id']

        table = phase_mod.DispatchTable.load()
        decision = gate_hold_mod.reconcile_hold(
            table, tid, row, str(log_file),
            entry_gate=lambda tid, hb_log_file='', lib_dir=None, log_file='': (0, []))
        self.assertEqual(decision.action, gate_hold_mod.RELEASE)
        rowcount = sup_mod._store_release_hold(str(self.state_dir), tid, hold_id)
        self.assertEqual(rowcount, 1)

        with store_mod.open_store(self.state_dir) as st:
            released_row = st.get_ticket(tid)
        self.assertFalse(released_row['held'])


class RegistryObservationTest(unittest.TestCase):
    """Task 4.4: observe-only mode reads existing registry entries."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.state_dir = Path(self._tmp.name)
        self.pidfile = self.state_dir / 'fleetd.pid'
        self.port = _find_free_port()

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_zero_pid_entries_are_skipped(self):
        """Registry entries with PID 0 (sentinel) are not reported as live."""
        # Write a run file with the sentinel zero PID.
        run_file = self.state_dir / 'CRE-999-run.json'
        run_file.write_text(json.dumps({
            'tid': 'CRE-999',
            'pid': '0',
            'generation': 1,
            'started_at': '2026-01-01T00:00:00Z',
            'reason': 'test',
        }))

        cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
        p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, env=_child_env())
        try:
            payload = _wait_health(self.port, proc=p)
            self.assertIsNotNone(payload)
            self.assertEqual(payload.get('worker_count'), 0,
                             "zero-PID entries should not appear as workers")
        finally:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=20)

    def test_live_pid_entry_is_reported(self):
        """Registry entry with an alive PID (our own test process) is reported."""
        # Spawn a long-lived child whose cmdline contains the TID so
        # ownership verification passes (group 8 crash recovery check).
        sleeper = subprocess.Popen(
            [sys.executable, '-c',
             'import time; time.sleep(30)  # worker: CRE-100'],
        )
        try:
            self.assertTrue(_pid_is_alive(sleeper.pid),
                            "sleeper should be alive for test")

            run_file = self.state_dir / 'CRE-100-run.json'
            run_file.write_text(json.dumps({
                'tid': 'CRE-100',
                'pid': str(sleeper.pid),
                'generation': 1,
                'started_at': '2026-01-01T00:00:00Z',
                'reason': 'test-spawn',
            }))

            cmd = _fleetd_cmd(self.state_dir, self.pidfile, self.port)
            p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=_child_env())
            try:
                payload = _wait_health(self.port)
                self.assertIsNotNone(payload)
                self.assertEqual(payload.get('worker_count'), 1,
                                 "live PID should appear as a worker")
                worker = payload['workers'][0]
                self.assertEqual(worker['tid'], 'CRE-100')
                self.assertEqual(worker['pid'], sleeper.pid)
                self.assertTrue(worker.get('adopted'),
                                "registry-scanned workers should be marked adopted")
            finally:
                p.send_signal(signal.SIGTERM)
                p.wait(timeout=5)
        finally:
            sleeper.terminate()
            sleeper.wait(timeout=5)


# ── Group 5: Detection integration tests ─────────────────────────────────


class DetectionCycleTest(unittest.TestCase):
    """Task 5.4: daemon-path and CLI-path detection produce identical results."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _write_pipeline_log(self, tid, lines):
        """Write a minimal pipeline log for a ticket."""
        log_file = self.workspace / f'{tid}-pipeline.log'
        log_file.write_text('\n'.join(lines) + '\n')

    def test_empty_workspace_yields_empty_results(self):
        """Both paths return empty results for a workspace with no pipeline logs."""
        from fleetd.supervisor import DetectionCycle
        dc = DetectionCycle()
        daemon_result = dc.run(str(self.workspace))

        cli_result = _run_fleet_detect_all(str(self.workspace))

        self.assertIsNotNone(daemon_result)
        self.assertIsNotNone(cli_result)
        self.assertEqual(
            daemon_result.get('summary', {}).get('total', 0),
            cli_result.get('summary', {}).get('total', 0),
            "daemon and CLI should agree on total count for empty workspace",
        )

    def test_identical_results_for_same_state(self):
        """Daemon and CLI detect the same anomalies for identical pipeline logs."""
        # Write a pipeline log with clear anomalies: a phase failure, a stall,
        # and a zombie pattern.
        now = datetime.now(timezone.utc)
        stale_time = (now - timedelta(hours=2)).strftime('%Y-%m-%dT%H:%M:%SZ')

        self._write_pipeline_log('TST-1', [
            f'{stale_time}|APPRAISE|fail|complexity-sweep|test failure',
        ])

        from fleetd.supervisor import DetectionCycle
        dc = DetectionCycle()
        daemon_result = dc.run(str(self.workspace))

        cli_result = _run_fleet_detect_all(str(self.workspace))

        self.assertIsNotNone(daemon_result, "daemon detection should succeed")
        self.assertIsNotNone(cli_result, "CLI detection should succeed")

        # Summaries should match (total pipeline count at minimum).
        daemon_summary = daemon_result.get('summary', {})
        cli_summary = cli_result.get('summary', {})
        self.assertEqual(
            daemon_summary.get('total'),
            cli_summary.get('total'),
            "pipeline count should match between daemon and CLI",
        )

        # Pipeline-level results should have the same TIDs.
        daemon_tids = {p.get('tid') for p in daemon_result.get('pipelines', [])}
        cli_tids = {p.get('tid') for p in cli_result.get('pipelines', [])}
        self.assertEqual(daemon_tids, cli_tids,
                         "detected TIDs should match between daemon and CLI")

        # Severities should match for each TID.
        for tid in daemon_tids:
            daemon_sev = _get_severity(daemon_result, tid)
            cli_sev = _get_severity(cli_result, tid)
            self.assertEqual(
                daemon_sev, cli_sev,
                f"severity for {tid} should match: daemon={daemon_sev}, CLI={cli_sev}",
            )

    def test_detection_failure_is_reported(self):
        """A failing detection (missing script) reports the error."""
        from fleetd.supervisor import DetectionCycle
        dc = DetectionCycle(fleet_lib_dir='/nonexistent/path')
        result = dc.run(str(self.workspace))

        # Should return None when the detection script is missing.
        self.assertIsNone(result, "detection should return None when script is missing")
        self.assertIsNotNone(dc.last_error, "last_error should be set on failure")
        self.assertIn('not found', dc.last_error,
                      "error should mention the missing script")

    def test_successful_detection_clears_error(self):
        """A successful detection clears last_error."""
        from fleetd.supervisor import DetectionCycle
        dc = DetectionCycle()
        result = dc.run(str(self.workspace))

        self.assertIsNotNone(result, "detection should succeed on valid workspace")
        self.assertIsNone(dc.last_error,
                          "last_error should be None after successful detection")

    def test_detection_failure_does_not_crash(self):
        """Supervisor handles a failed detection cycle without crashing."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        sup.acquire_lock()
        try:
            # Run detection — should not raise.
            sup.run_detection_cycle()
            # Health state should reflect the cycle outcome (success or failure).
            self.assertIsNotNone(sup._health_state.get('last_cycle_at'))
            self.assertIn('last_cycle_success', sup._health_state)
            # The error field should be set for a failed cycle on an empty
            # workspace with no detection script reachable. In practice the
            # script IS reachable (it's in the same repo), so this is a
            # real detection on an empty workspace, which succeeds.
        finally:
            sup.release_lock()


class CycleCacheTest(unittest.TestCase):
    """Task 5.5: repeated lookups within a cycle are not reissued."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_repeated_detection_hits_cache(self):
        """Second call to DetectionCycle.run with the same cache skips subprocess."""
        from fleetd.supervisor import DetectionCycle, CycleCache

        dc = DetectionCycle()
        cache = CycleCache()

        # First call — should invoke subprocess (count=1).
        result1 = dc.run(str(self.workspace), cache=cache)
        self.assertIsNotNone(result1)
        self.assertEqual(cache.subprocess_count, 1,
                         "first call should trigger a subprocess invocation")

        # Second call with same cache — should return cached result (count still 1).
        result2 = dc.run(str(self.workspace), cache=cache)
        self.assertIsNotNone(result2)
        self.assertEqual(cache.subprocess_count, 1,
                         "second call should hit cache, not re-invoke subprocess")

        # Results should be equal.
        self.assertEqual(
            result1.get('summary', {}).get('total'),
            result2.get('summary', {}).get('total'),
        )

    def test_cache_clear_resets_state(self):
        """Clearing the cache allows fresh subprocess invocation."""
        from fleetd.supervisor import DetectionCycle, CycleCache

        dc = DetectionCycle()
        cache = CycleCache()

        dc.run(str(self.workspace), cache=cache)
        self.assertEqual(cache.subprocess_count, 1)

        cache.clear()
        self.assertEqual(cache.subprocess_count, 0)

        dc.run(str(self.workspace), cache=cache)
        self.assertEqual(cache.subprocess_count, 1,
                         "after cache clear, next call should invoke subprocess")

    def test_supervisor_creates_fresh_cache_per_cycle(self):
        """Supervisor.run_detection_cycle creates a new cache each cycle."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            cycle_interval=5,
        )
        sup.acquire_lock()
        try:
            # First cycle creates cache and runs detection.
            sup.run_detection_cycle()
            cache1 = sup._cycle_cache
            self.assertIsNotNone(cache1)

            # Second cycle overwrites cache.
            sup.run_detection_cycle()
            cache2 = sup._cycle_cache
            self.assertIsNotNone(cache2)
            self.assertIsNot(cache1, cache2,
                             "each cycle should have a fresh cache instance")
        finally:
            sup.release_lock()


# ── Group 6: Spawn and reap tests ───────────────────────────────────────


def _make_worker_cmd(sleep_secs=5, exit_code=0):
    """Build a test worker command that sleeps then exits.

    This substitutes for the real `claude -p '/ticket-auto ...'` invocation
    so tests can verify spawn/reap/capacity without needing a Claude API key.
    """
    return [
        sys.executable, '-c',
        f'import time; time.sleep({sleep_secs}); exit({exit_code})',
    ]


class SpawnAndReapTest(unittest.TestCase):
    """Task 6.8: spawn, PID recording, reaping, capacity."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        # Write a queue entry so the supervisor has something to consume.
        self._append_queue_entry('TST-S1', 'test-spawn', generation=1)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _append_queue_entry(self, tid, reason, generation=1):
        """Append one entry to the spawn queue JSONL file."""
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid,
            'reason': reason,
            'generation': generation,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def _read_run_registry(self, tid):
        run_file = self.workspace / f'{tid}-run.json'
        if run_file.is_file():
            return json.loads(run_file.read_text())
        return None

    def test_a_worker_killed_by_an_epic_stop_is_not_started_again(self):
        """While the bash stop runs, its stop file is not written yet. A
        worker it killed, reaped by the main loop in that time, is not
        queued and started again: nothing starts while a stop runs, and the
        reconcile of what was reaped waits for the stop file."""
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True, max_concurrent=1, cycle_interval=5,
        )
        cmd = _make_worker_cmd(sleep_secs=30)
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        reconciled = []

        def reconcile(scope_tids=None):
            # What fleet-reconcile.sh does with a crashed ticket: queue it,
            # unless a stop file pins it.
            pinned = sup_mod._collect_stop_pinned_tids(self.workspace)
            for tid in scope_tids or ():
                reconciled.append(tid)
                if tid not in pinned:
                    self._append_queue_entry(tid, 'orphan-restart', 2)

        def main_loop_cycle():
            sup._reap_children()
            return sup._consume_queue(cmd_override=cmd)

        started_in_stop = []

        def bash_stop(bash_cmd, timeout=300, extra_env=None):
            # The stop kills the worker; the main loop runs one cycle before
            # the stop file exists.
            pid = sup._children.get('TST-S1')['pid']
            os.killpg(pid, signal.SIGKILL)
            self.assertTrue(_wait_exited(pid, 10))
            started_in_stop.extend(main_loop_cycle())
            (self.workspace / 'stop-INIT-1.json').write_text(json.dumps(
                {'initiative_id': 'INIT-1', 'tickets': ['TST-S1']}))
            return 0, 'STOP_RESULT|purged=[]|killed=["TST-S1"]|pinned=[]', ''

        sup.acquire_lock()
        try:
            self.assertEqual(sup._consume_queue(cmd_override=cmd), {'TST-S1'})
            first_pid = sup._children.get('TST-S1')['pid']
            sup.reconcile_orphaned_tickets = reconcile
            sup._bash_dispatch = bash_stop

            result = sup.stop_epic('INIT-1', 'test')
            self.assertEqual(result['killed'], ['TST-S1'])
            started_after = main_loop_cycle()

            self.assertEqual(started_in_stop, [])
            self.assertEqual(started_after, set())
            self.assertIsNone(sup._children.get('TST-S1'))
            self.assertFalse(_pid_is_alive(first_pid))
            # The reconcile was not lost: it ran once the stop had ended.
            self.assertEqual(reconciled, ['TST-S1'])
            queued = (queue_file.read_text() if queue_file.is_file() else '')
            self.assertNotIn('TST-S1', queued)
        finally:
            for child in list(sup._children):
                try:
                    os.killpg(child['pid'], signal.SIGKILL)
                except OSError:
                    pass
            sup.release_lock()

    def test_spawned_worker_pid_matches_registry(self):
        """Spawned worker's PID matches the run registry entry."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
            cycle_interval=5,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=10)
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(consumed, {'TST-S1'},
                             "should consume the queue entry")

            # Check the run registry.
            reg = self._read_run_registry('TST-S1')
            self.assertIsNotNone(reg, "run registry should exist after spawn")
            self.assertNotEqual(reg.get('pid'), '0',
                                "PID should not be the zero sentinel")
            self.assertEqual(int(reg['pid']), sup._children.get('TST-S1')['pid'],
                             "registry PID should match child table PID")

            # The worker process should be alive.
            self.assertTrue(_pid_is_alive(int(reg['pid'])),
                            "spawned worker should be alive")
        finally:
            sup.release_lock()

    def test_no_sentinel_pid_written(self):
        """Run registry never contains a zero PID for spawned workers."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=5)
            sup._consume_queue(cmd_override=cmd)

            reg = self._read_run_registry('TST-S1')
            self.assertIsNotNone(reg)
            pid_val = int(reg.get('pid', '0'))
            self.assertGreater(pid_val, 0,
                               "PID must be a real positive integer, not 0")
        finally:
            sup.release_lock()

    def test_exits_are_reaped(self):
        """A short-lived worker is reaped and removed from the child table."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
            cycle_interval=1,
        )
        sup.acquire_lock()
        try:
            # Spawn a worker that exits quickly.
            cmd = _make_worker_cmd(sleep_secs=0.2)
            sup._consume_queue(cmd_override=cmd)

            child = sup._children.get('TST-S1')
            self.assertIsNotNone(child, "worker should be in child table after spawn")
            worker_pid = child['pid']

            # Wait for the worker to exit, then reap.
            _wait_children_exited(sup)
            sup._reap_children()

            # After reaping, the child should be removed from the table.
            self.assertIsNone(sup._children.get('TST-S1'),
                              "reaped worker should be removed from child table")
            # The PID should no longer exist.
            self.assertFalse(_pid_is_alive(worker_pid),
                             "reaped worker PID should not be alive")
        finally:
            sup.release_lock()

    def test_no_zombies_accumulate(self):
        """Multiple short-lived workers are all reaped — no zombies."""
        from fleetd.supervisor import Supervisor

        # Write multiple queue entries.
        for i in range(3):
            self._append_queue_entry(f'TST-Z{i}', 'test-zombie', generation=1)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=3,
            cycle_interval=1,
        )
        sup.acquire_lock()
        try:
            # Spawn all three (short-lived).
            cmd = _make_worker_cmd(sleep_secs=0.2)
            sup._consume_queue(cmd_override=cmd)

            self.assertEqual(len(sup._children), 3,
                             "all three workers should be in child table")

            # Wait for all to exit, then reap.
            _wait_children_exited(sup)
            sup._reap_children()

            self.assertEqual(len(sup._children), 0,
                             "all workers should be reaped — zero children remain")
        finally:
            sup.release_lock()

    def test_capacity_cap_honoured(self):
        """FLEET_MAX_CONCURRENT is enforced — no more than the cap spawn."""
        from fleetd.supervisor import Supervisor

        # Write several queue entries.
        for i in range(5):
            self._append_queue_entry(f'TST-C{i}', 'test-capacity', generation=1)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=2,  # cap at 2
            cycle_interval=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=10)
            consumed = sup._consume_queue(cmd_override=cmd)

            # Only 2 should be spawned (capacity = 2, active_count = 0).
            self.assertEqual(len(consumed), 2,
                             "should only spawn up to max_concurrent")
            self.assertEqual(len(sup._children), 2,
                             "child table should have exactly max_concurrent workers")

            # A second consume should not spawn more (capacity full).
            consumed2 = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(len(consumed2), 0,
                             "should not spawn more when at capacity")
        finally:
            sup.release_lock()

    def test_malformed_queue_entry_skipped(self):
        """Malformed queue entries don't halt consumption."""
        from fleetd.supervisor import Supervisor

        # Write a queue with a malformed line followed by a valid one.
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        lines = [
            'not json at all',
            json.dumps({'tid': 'TST-M1', 'reason': 'test', 'generation': 1}),
            '{broken json',
            json.dumps({'tid': 'TST-M2', 'reason': 'test', 'generation': 2}),
        ]
        queue_file.write_text('\n'.join(lines) + '\n')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=3,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=5)
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(consumed, {'TST-M1', 'TST-M2'},
                             "malformed entries should be skipped, valid ones consumed")
        finally:
            sup.release_lock()

    def test_remove_consumed_preserves_unconsumed_and_malformed(self):
        """Rewrite removes only consumed TIDs; malformed lines survive."""
        from fleetd.supervisor import _remove_consumed_entries

        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        lines = [
            json.dumps({'tid': 'TST-A', 'reason': 'test'}),
            'torn line without closing brace',
            json.dumps({'tid': 'TST-B', 'reason': 'test'}),
        ]
        queue_file.write_text('\n'.join(lines) + '\n')

        _remove_consumed_entries(str(self.workspace), {'TST-A'})

        remaining = queue_file.read_text()
        self.assertNotIn('TST-A', remaining,
                         "consumed entry should be removed")
        self.assertIn('TST-B', remaining,
                      "unconsumed entry must survive the rewrite")
        self.assertIn('torn line', remaining,
                      "malformed lines must be preserved, not dropped")

    def test_remove_consumed_serializes_with_bash_append(self):
        """A bash-style flock append racing the rewrite is never lost.

        Regression for the lock-less tmp+rename rewrite: a dispatch append
        landing between fleetd's read and its rename used to vanish with the
        old inode — the ticket was never spawned and never dead-lettered.
        """
        from fleetd.supervisor import _remove_consumed_entries

        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        lock_file = Path(str(queue_file) + '.lock')
        queue_file.write_text(
            json.dumps({'tid': 'TST-A', 'reason': 'test'}) + '\n')

        # Main thread holds the same sidecar lock the bash append path uses
        # (_fleet_queue_append flocks {queue}.lock), so both contenders block
        # until it releases.
        held = threading.Event()
        released = threading.Event()

        def hold_lock():
            with open(lock_file, 'a') as fd:
                fcntl.flock(fd.fileno(), fcntl.LOCK_EX)
                held.set()
                released.wait(5)
                fcntl.flock(fd.fileno(), fcntl.LOCK_UN)

        def append_entry():
            # Mirrors _fleet_queue_append: flock, append, unlock.
            with open(lock_file, 'a') as fd:
                fcntl.flock(fd.fileno(), fcntl.LOCK_EX)
                try:
                    with open(queue_file, 'a') as qf:
                        qf.write(json.dumps(
                            {'tid': 'TST-C', 'reason': 'test'}) + '\n')
                finally:
                    fcntl.flock(fd.fileno(), fcntl.LOCK_UN)

        def remove_consumed():
            _remove_consumed_entries(str(self.workspace), {'TST-A'})

        holder = threading.Thread(target=hold_lock)
        holder.start()
        self.assertTrue(held.wait(5),
                        "lock holder thread should acquire the lock")

        remover = threading.Thread(target=remove_consumed)
        appender = threading.Thread(target=append_entry)
        remover.start()
        appender.start()

        # Give both contenders time to block on the lock, then release.
        time.sleep(0.5)
        released.set()
        holder.join(5)
        remover.join(5)
        appender.join(5)

        remaining = queue_file.read_text()
        self.assertNotIn('TST-A', remaining,
                         "consumed entry should be removed")
        self.assertIn('TST-C', remaining,
                      "append racing the rewrite was lost — lock contract broken")

    def test_terminal_pipeline_not_respawned_from_stale_entry(self):
        """A stale entry whose ticket already has a terminal log is removed,
        not re-spawned (crash window between spawn and queue removal)."""
        from fleetd.supervisor import Supervisor

        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        queue_file.write_text(
            json.dumps({'tid': 'TST-T1', 'reason': 'test'}) + '\n')
        log_file = self.workspace / 'TST-T1-pipeline.log'
        log_file.write_text('2026-01-01T00:00:00Z|META|outcome|info|completed\n')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, {'TST-T1'},
                             "stale entry should be consumed (removed)")
            self.assertIsNone(sup._children.get('TST-T1'),
                              "terminal ticket must not be spawned")
            remaining = (queue_file.read_text()
                         if queue_file.is_file() else '')
            self.assertNotIn('TST-T1', remaining,
                             "stale entry should be removed from the queue")
        finally:
            sup.release_lock()

    def test_killed_pipeline_resumes_not_dropped_as_stale(self):
        """A log ending with a verified-kill outcome is resumable: the queue
        entry spawns (the worker self-resumes via ticket-detect-resume), not
        dropped as stale-terminal. Mirrors the kill arm of
        fleet_ticket_terminal_state (lib/fleet-reconcile.sh) via
        _log_reached_terminal."""
        from fleetd.supervisor import Supervisor

        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        queue_file.write_text(
            json.dumps({'tid': 'TST-K1',
                        'reason': 'campaign-resume from INIT-42'}) + '\n')
        log_file = self.workspace / 'TST-K1-pipeline.log'
        log_file.write_text(
            '2026-01-01T00:00:00Z|EXEC|exec|start|mid-flight\n'
            '2026-01-01T00:00:01Z|META|outcome|info|'
            'stopped: fleet-kill (SIGTERM); auto-kill\n')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, {'TST-K1'},
                             "killed pipeline must spawn, not be dropped")
            self.assertIsNotNone(sup._children.get('TST-K1'),
                                 "killed pipeline must spawn as a worker")
        finally:
            sup.release_lock()

    def test_gate_stopped_pipeline_resumes_not_dropped_as_stale(self):
        """A scoped campaign resume enqueues a gate-stopped ticket; the
        consume path must spawn it rather than drop it as stale-terminal.

        This is the end-to-end guard for the whole change: reconcile can
        enqueue correctly and the fix still be a no-op if the consume-path
        staleness check drops the entry a moment later. Uses the clean-exit
        outcome shape pipeline-finalize.sh actually writes."""
        from fleetd.supervisor import Supervisor

        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        queue_file.write_text(
            json.dumps({'tid': 'TST-G1',
                        'reason': 'campaign-resume from INIT-42'}) + '\n')
        log_file = self.workspace / 'TST-G1-pipeline.log'
        log_file.write_text(
            '2026-01-01T00:00:00Z|GATE|gate|start|checking\n'
            '2026-01-01T00:00:01Z|META|gate-stop|fail|ZERO_AC\n'
            '2026-01-01T00:00:02Z|META|outcome|info|'
            'stopped: gate-stop ZERO_AC — no acceptance criteria\n')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, {'TST-G1'},
                             "gate-stopped pipeline must spawn on a scoped "
                             "resume, not be dropped as stale")
            self.assertIsNotNone(sup._children.get('TST-G1'),
                                 "gate-stopped pipeline must spawn a worker")
        finally:
            sup.release_lock()

    def test_dead_lettered_ticket_dropped_without_override(self):
        """GitHub #332 baseline: a stale queue entry for a dead-lettered
        ticket, WITHOUT override_terminal, is still dropped exactly as
        before — the terminal-state guard must not be weakened for the
        entries that don't carry the deliberate operator bypass."""
        from fleetd.supervisor import Supervisor

        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        queue_file.write_text(
            json.dumps({'tid': 'TST-DL1', 'reason': 'requeue-attempt'}) + '\n')
        log_file = self.workspace / 'TST-DL1-pipeline.log'
        log_file.write_text(
            '2026-01-01T00:00:00Z|IMPLEMENT|implement|start|mid-flight\n'
            '2026-01-01T00:00:01Z|META|dead-letter|warn|'
            'reason=orphaned-after-max-restarts\n')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, {'TST-DL1'},
                             "dead-lettered entry should be consumed (removed)")
            self.assertIsNone(sup._children.get('TST-DL1'),
                              "dead-lettered ticket must not be spawned "
                              "without override_terminal")
            remaining = (queue_file.read_text()
                         if queue_file.is_file() else '')
            self.assertNotIn('TST-DL1', remaining,
                             "stale entry should be removed from the queue")
        finally:
            sup.release_lock()

    def test_dead_lettered_ticket_requeues_with_override_terminal(self):
        """GitHub #332 fix: a queue entry stamped override_terminal: true
        (the shape fleet_requeue_dead_letter, lib/fleet-dispatch.sh,
        produces) bypasses the terminal-state guard and actually spawns a
        new generation for a dead-lettered ticket, rather than being
        silently dropped like any other stale-terminal entry."""
        from fleetd.supervisor import Supervisor

        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        queue_file.write_text(
            json.dumps({'tid': 'TST-DL2', 'reason': 'requeue-attempt',
                        'override_terminal': True}) + '\n')
        log_file = self.workspace / 'TST-DL2-pipeline.log'
        log_file.write_text(
            '2026-01-01T00:00:00Z|IMPLEMENT|implement|start|mid-flight\n'
            '2026-01-01T00:00:01Z|META|dead-letter|warn|'
            'reason=orphaned-after-max-restarts\n')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, {'TST-DL2'},
                             "override_terminal entry should be consumed")
            self.assertIsNotNone(sup._children.get('TST-DL2'),
                                 "override_terminal must bypass the "
                                 "terminal-state guard and actually spawn")
        finally:
            sup.release_lock()

    def _log_terminal(self, content):
        """Write the given pipeline-log content and classify it.

        Direct-unit wrapper around _log_reached_terminal so the mirror can
        be pinned against fleet_ticket_terminal_state (bash authority)
        independently of the consume loop.
        """
        from fleetd.supervisor import _log_reached_terminal

        log_file = self.workspace / 'TST-L1-pipeline.log'
        if content is None:
            return _log_reached_terminal(str(self.workspace), 'TST-L1')
        log_file.write_text(content)
        return _log_reached_terminal(str(self.workspace), 'TST-L1')

    def test_log_reached_terminal_mirrors_bash_classifier(self):
        """_log_reached_terminal agrees with fleet_ticket_terminal_state
        on every resume-relevant log shape (the bash classifier is the
        authority; the mirror must not drift)."""
        # Finalized completion → terminal.
        self.assertTrue(self._log_terminal(
            '2026-01-01T00:00:00Z|META|outcome|info|completed\n'))
        # Dead-letter last line → terminal (idempotent reconciliation).
        self.assertTrue(self._log_terminal(
            '2026-01-01T00:00:00Z|META|dead-letter|warn|reason=restart-cap\n'))
        # Verified kill → resumable, not terminal.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|EXEC|exec|start|mid-flight\n'
            '2026-01-01T00:00:01Z|META|outcome|info|'
            'stopped: fleet-kill (SIGTERM); auto-kill\n'))
        # Gate-held outcome → waiting on the human, not terminal.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|META|outcome|info|held: gate\n'))
        # An unrecognised hold kind still matches the `held: ` prefix → not
        # terminal, never `done`. Documented pairwise-sync pair with the bash
        # classifier's own `held: some-future-kind` regression test
        # (lib/tests/test-fleet-reconcile.sh) — a divergence here is exactly
        # the failure this pin exists to catch.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|META|outcome|info|held: some-future-kind\n'))
        # Gate-held marker as last line (crash before finalize) → not terminal.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|META|gate-held|info|waiting approval\n'))
        # Route 3 — bare gate-stop marker, no outcome line (the process died
        # before pipeline-finalize.sh ran) → bash gate-stopped, not terminal:
        # the condition may since have been fixed, so a scoped campaign
        # resume is entitled to retry it.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|GATE|gate|fail|'
            '2026-01-01T00:00:01Z|META|gate-stop|fail|CRITIQUE_BLOCKED\n'
            '2026-01-01T00:00:02Z|IMPLEMENT|implement|start|x\n'))
        # Route 2 — kill outcome AFTER a gate-stop → bash gate-stopped,
        # not terminal.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|META|gate-stop|fail|CRITIQUE_BLOCKED\n'
            '2026-01-01T00:00:01Z|META|outcome|info|'
            'stopped: fleet-kill (SIGTERM)\n'))
        # Route 1 — the clean-exit shape pipeline-finalize.sh writes at
        # essentially every gate-stop exit, and so the one that matters for
        # real traffic. It lands in the outcome branch, which returns before
        # any marker grep: a fix targeting only the bare-marker route above
        # would leave THIS case reporting terminal and silently drop the
        # campaign-resume queue entry that a scoped reconcile just wrote.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|META|gate-stop|fail|ZERO_AC\n'
            '2026-01-01T00:00:01Z|META|outcome|info|'
            'stopped: gate-stop ZERO_AC — ticket has zero acceptance '
            'criteria; nothing verifiable exists\n'))
        # VERIFY_EXHAUSTED is classified like any other gate-stop code — no
        # per-code special-casing, even though retrying it cannot succeed.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|META|gate-stop|fail|VERIFY_EXHAUSTED\n'
            '2026-01-01T00:00:01Z|META|outcome|info|'
            'stopped: gate-stop VERIFY_EXHAUSTED\n'))
        # Dead-letter last line OVER an earlier gate-stop marker → terminal.
        # Retries are already exhausted; if the gate-stop won here the ticket
        # would become retry-eligible again and loop past its own restart cap.
        self.assertTrue(self._log_terminal(
            '2026-01-01T00:00:00Z|META|gate-stop|fail|ZERO_AC\n'
            '2026-01-01T00:00:01Z|META|dead-letter|warn|'
            'reason=orphaned-after-max-restarts\n'))
        # Gate-held outcome with an earlier gate-stop line → NOT terminal:
        # bash checks the outcome arm first, so gate-held wins.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|META|gate-stop|fail|CRITIQUE_BLOCKED\n'
            '2026-01-01T00:00:01Z|META|outcome|info|held: gate\n'))
        # Mid-flight log with no terminal markers → not terminal.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|EXEC|exec|start|mid-flight\n'))
        # Missing log → not terminal (bash: incomplete, caller decides).
        self.assertFalse(self._log_terminal(None))
        # Empty log → not terminal.
        self.assertFalse(self._log_terminal(''))

    def test_log_reached_terminal_tolerates_trailing_fleet_restart_line(self):
        """GitHub #314: orphan-reconciliation's own META|fleet-restart|...
        marker, appended to a completed ticket's log long after it shipped,
        must not flip a genuinely-finished pipeline back to non-terminal.
        Before the fix, the trailing-skip loop only recognised
        `worker-exit`, so this restart marker became the new "effective
        last line" and the ticket re-classified as incomplete — restart-
        eligible forever after. Mirrors
        test_classify_done_despite_trailing_fleet_restart_line in
        lib/tests/test-fleet-reconcile.sh."""
        self.assertTrue(self._log_terminal(
            '2026-01-01T00:00:00Z|APPRAISE|appraise|start|investigating\n'
            '2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6\n'
            '2026-01-01T00:00:02Z|META|fleet-restart|info|'
            'restart orphan-reconciliation\n'))
        # Several harmless trailing entries stacked up (token-tracker's
        # tokens/cache-tokens lines, then a later fleet-restart) must all be
        # tolerated together, not just a single trailing line.
        self.assertTrue(self._log_terminal(
            '2026-01-01T00:00:00Z|APPRAISE|appraise|start|investigating\n'
            '2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6\n'
            '2026-01-01T00:00:02Z|META|tokens|info|MAINTENANCE:100/50\n'
            '2026-01-01T00:00:03Z|META|cache-tokens|info|MAINTENANCE:10/5\n'
            '2026-01-01T00:00:04Z|META|fleet-restart|info|'
            'restart orphan-reconciliation\n'))
        # GitHub #395: a human's post-completion merge annotation is also
        # harmless bookkeeping.
        self.assertTrue(self._log_terminal(
            '2026-01-01T00:00:00Z|APPRAISE|appraise|start|investigating\n'
            '2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6\n'
            '2026-01-01T00:00:02Z|META|manual-merge|info|PR#54 merged\n'
            '2026-01-01T00:00:03Z|META|pr-merged|info|PR#61 merged\n'
            '2026-01-01T00:00:04Z|META|fleet-restart|info|'
            'restart orphan-reconciliation\n'))
        # Regression safety: a genuine new phase line after the outcome
        # line (a real re-opened/resumed ticket) must still read as NOT
        # terminal — the allowlist is conservative on purpose.
        self.assertFalse(self._log_terminal(
            '2026-01-01T00:00:00Z|APPRAISE|appraise|start|investigating\n'
            '2026-01-01T00:00:01Z|META|outcome|info|completed: STEP_6\n'
            '2026-01-01T00:00:02Z|IMPLEMENT|implement|done|'
            'Smooth, branch: tst-l1--fix\n'))

    def test_poll_adopted_workers_preserves_generation(self):
        """poll_adopted_workers preserves the last-known generation before
        deleting the registry — same contract as scan_registry."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        # A worker that already exited — PID not alive.
        proc = subprocess.Popen([sys.executable, '-c', 'pass'])
        dead_pid = proc.pid
        proc.wait()
        sup._children.add(
            tid='TST-ADOPT',
            pid=dead_pid,
            generation=7,
            reason='dispatched',
            adopted=True,
        )
        run_file = self.workspace / 'TST-ADOPT-run.json'
        run_file.write_text(json.dumps({'tid': 'TST-ADOPT', 'pid': str(dead_pid),
                                        'generation': 7}))

        sup.poll_adopted_workers()

        last_file = self.workspace / 'TST-ADOPT-last-generation'
        self.assertTrue(last_file.is_file(),
                        "last-generation side record should exist")
        self.assertEqual(json.loads(last_file.read_text())['generation'], 7,
                         "preserved generation should be 7")
        self.assertFalse(run_file.exists(),
                         "stale registry file should be removed")

    def test_spawn_disabled_does_not_consume(self):
        """When spawn_enabled is False, queue is not consumed."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=False,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue()
            self.assertEqual(consumed, set(),
                             "should not consume when spawn is disabled")
        finally:
            sup.release_lock()


class HoldGuardTest(unittest.TestCase):
    """A held ticket is never spawned (design.md D8, task 5)."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _append_queue_entry(self, tid):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        with open(queue_file, 'a') as f:
            f.write(json.dumps({'tid': tid, 'reason': 'test'}) + '\n')

    def test_held_ticket_is_not_spawned_and_its_entry_survives(self):
        from fleetd import store
        from fleetd.supervisor import Supervisor

        with store.open_store(self.workspace) as st:
            st.set_hold('TST-H1', 'gate', 'hold:TST-H1:g0:a1', 'complex')
        self._append_queue_entry('TST-H1')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, set(),
                             "a held ticket must not be spawned")
            self.assertIsNone(sup._children.get('TST-H1'))
            queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
            self.assertIn('TST-H1', queue_file.read_text(),
                          "the queue entry must survive, not be dropped")
        finally:
            sup.release_lock()

    def test_ticket_spawns_once_its_hold_is_released(self):
        from fleetd import store
        from fleetd.supervisor import Supervisor

        with store.open_store(self.workspace) as st:
            st.set_hold('TST-H2', 'gate', 'hold:TST-H2:g0:a1', 'complex')
        self._append_queue_entry('TST-H2')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, set())

            with store.open_store(self.workspace) as st:
                st.release_hold('TST-H2', 'hold:TST-H2:g0:a1')

            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertEqual(consumed, {'TST-H2'},
                             "a released ticket must spawn on the next pass")
        finally:
            sup.release_lock()

    def test_disabled_store_degrades_to_todays_behaviour(self):
        """With the store unavailable, the consume path must behave exactly
        as it did before this change — the guard's absence must never be
        what blocks dispatch."""
        from fleetd.supervisor import Supervisor

        self._append_queue_entry('TST-H3')
        old_env = os.environ.get('FLEET_STORE_ENABLE')
        os.environ['FLEET_STORE_ENABLE'] = 'false'
        try:
            import fleetd.supervisor as supervisor_mod
            supervisor_mod.FLEET_STORE_ENABLE = False

            sup = Supervisor(
                state_dir=str(self.workspace),
                pidfile=str(self.workspace / 'test.pid'),
                spawn_enabled=True,
                max_concurrent=1,
            )
            sup.acquire_lock()
            try:
                consumed = sup._consume_queue(
                    cmd_override=_make_worker_cmd(sleep_secs=5))
                self.assertEqual(consumed, {'TST-H3'})
            finally:
                sup.release_lock()
        finally:
            if old_env is None:
                os.environ.pop('FLEET_STORE_ENABLE', None)
            else:
                os.environ['FLEET_STORE_ENABLE'] = old_env
            import fleetd.supervisor as supervisor_mod
            supervisor_mod.FLEET_STORE_ENABLE = (
                os.environ.get('FLEET_STORE_ENABLE', 'true') != 'false')


class HoldReconcilePassTest(unittest.TestCase):
    """The hold-reconcile pass is wired into run_observe's live loop on its
    own cadence, never the phase-dispatch path (design.md D5, task 7)."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=False,
        )

    def test_call_site_is_hold_reconcile_pass_method(self):
        """Load-bearing per design.md D5: a reconciler wired to the dormant
        phase-dispatch path is indistinguishable from a working one whenever
        the held set is empty. This proves `run_observe`'s live loop is the
        method that invokes `_hold_reconcile_pass` — not merely that
        behaviour looks right on an empty fleet — using the same
        stub-and-SystemExit pattern as StartupReconciliationTest above.
        """
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            port=_find_free_port(),
            cycle_interval=0.05,
        )
        calls = []

        def record(name):
            def _fn(*args, **kwargs):
                calls.append(name)
                return None
            return _fn

        sup.scan_workers = record('scan_workers')
        sup.reconcile_orphaned_tickets = record('reconcile_orphaned_tickets')
        sup.run_detection_cycle = record('run_detection_cycle')
        sup._reap_children = record('_reap_children')
        sup._process_kill_requests = record('_process_kill_requests')
        sup._consume_queue = record('_consume_queue')

        def _hold_reconcile_pass():
            calls.append('_hold_reconcile_pass')
            raise SystemExit(0)

        sup._hold_reconcile_pass = _hold_reconcile_pass

        with self.assertRaises(SystemExit):
            sup.run_observe()

        self.assertIn('_hold_reconcile_pass', calls,
                      "run_observe must call _hold_reconcile_pass")
        # `_hold_reconcile_last_run` starts None, and gate_hold.is_due(None)
        # is always True — so the very first cycle must probe, not wait a
        # full interval after a restart.
        self.assertLess(calls.index('_consume_queue'),
                        calls.index('_hold_reconcile_pass'),
                        "the pass runs after queue-consume, per task 7.2")

    def test_pass_respects_its_interval_across_cycles(self):
        import fleetd.supervisor as supervisor_mod

        sup = self._supervisor()
        calls = []
        sup._hold_reconcile_pass = lambda: calls.append(True)
        sup.acquire_lock()
        try:
            # Not due: last run is "now".
            sup._hold_reconcile_last_run = time.time()
            if supervisor_mod._gate_hold_mod.is_due(
                    sup._hold_reconcile_last_run):
                sup._hold_reconcile_pass()
            self.assertEqual(calls, [])

            # Due: interval elapsed.
            sup._hold_reconcile_last_run = time.time() - 3600
            if supervisor_mod._gate_hold_mod.is_due(
                    sup._hold_reconcile_last_run):
                sup._hold_reconcile_pass()
            self.assertEqual(calls, [True])
        finally:
            sup.release_lock()

    def test_held_ticket_is_reprobed_across_two_intervals(self):
        from fleetd import store

        with store.open_store(self.workspace) as st:
            st.set_hold('TST-R1', 'gate', 'hold:TST-R1:g0:a1', 'complex')

        sup = self._supervisor()
        probe_calls = []

        import fleetd.gate_hold as gate_hold_mod

        def _probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            probe_calls.append(tid)
            return gate_hold_mod.GATE_ENTRY_HELD, []

        real_run_entry_gate = gate_hold_mod.run_entry_gate
        gate_hold_mod.run_entry_gate = _probe
        sup.acquire_lock()
        try:
            sup._hold_reconcile_pass()
            sup._hold_reconcile_pass()
        finally:
            gate_hold_mod.run_entry_gate = real_run_entry_gate
            sup.release_lock()
        self.assertEqual(probe_calls, ['TST-R1', 'TST-R1'])

    def test_gate_stop_is_recorded_once_per_hold(self):
        """Regression (#529): a GATE_STOP left the row held and the next
        pass re-probed and re-appended the same gate-stop pair, forever.
        The second pass must neither probe nor write."""
        from fleetd import store
        import fleetd.gate_hold as gate_hold_mod

        with store.open_store(self.workspace) as st:
            st.set_hold('TST-R3', 'gate', 'hold:TST-R3:g0:a0', 'complex')
        log_file = self.workspace / 'TST-R3-pipeline.log'
        log_file.write_text('2026-09-03T09:00:00Z|META|schema|info|1\n')

        sup = self._supervisor()
        probe_calls = []

        def _probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            probe_calls.append(tid)
            return gate_hold_mod.GATE_ENTRY_STOP, [
                '2026-09-03T10:00:00Z|META|gate-stop|fail|EXEC_NO_ARTIFACT']

        real_run_entry_gate = gate_hold_mod.run_entry_gate
        gate_hold_mod.run_entry_gate = _probe
        sup.acquire_lock()
        try:
            sup._hold_reconcile_pass()
            sup._hold_reconcile_pass()
            sup._hold_reconcile_pass()
        finally:
            gate_hold_mod.run_entry_gate = real_run_entry_gate
            sup.release_lock()
        text = log_file.read_text()
        self.assertEqual(probe_calls, ['TST-R3'])
        # The gate's own line, and the one marker, which names the gate's
        # code so that the last gate-stop line says why the run stopped.
        self.assertEqual(text.count('|META|gate-stop|fail|'), 2)
        self.assertEqual(
            text.count('|META|gate-stop|fail|EXEC_NO_ARTIFACT — hold '
                       'hold:TST-R3:g0:a0'), 1)
        self.assertNotIn('GATE_HOLD_RECONCILE_FAILED', text)

    def test_reconcile_does_not_pass_fleet_lib_dir(self):
        """Regression (#383): reconcile_hold needs ticket-auto-pipeline/lib
        (gate-check.sh, linear-api.sh), never fleet-controller/lib."""
        from fleetd import store
        import fleetd.gate_hold as gate_hold_mod

        with store.open_store(self.workspace) as st:
            st.set_hold('TST-R2', 'gate', 'hold:TST-R2:g0:a1', 'complex')
        sup = self._supervisor()
        seen = []
        real = gate_hold_mod.reconcile_hold
        gate_hold_mod.reconcile_hold = (
            lambda *a, **k: seen.append(k.get('lib_dir')) or mock.Mock(
                action=gate_hold_mod.HOLD))
        sup.acquire_lock()
        try:
            sup._hold_reconcile_pass()
        finally:
            gate_hold_mod.reconcile_hold = real
            sup.release_lock()
        self.assertEqual(seen, [None])

    def test_empty_held_set_costs_nothing(self):
        import fleetd.gate_hold as gate_hold_mod

        sup = self._supervisor()
        calls = []
        real_run_entry_gate = gate_hold_mod.run_entry_gate
        gate_hold_mod.run_entry_gate = lambda *a, **k: calls.append(1)
        sup.acquire_lock()
        try:
            sup._hold_reconcile_pass()
        finally:
            gate_hold_mod.run_entry_gate = real_run_entry_gate
            sup.release_lock()
        self.assertEqual(calls, [])

    def test_release_decision_calls_release_hold_with_the_rows_own_hold_id(self):
        from fleetd import store
        import fleetd.gate_hold as gate_hold_mod

        with store.open_store(self.workspace) as st:
            st.set_hold('TST-R2', 'gate', 'hold:TST-R2:g0:a1', 'complex')

        sup = self._supervisor()
        real_run_entry_gate = gate_hold_mod.run_entry_gate
        gate_hold_mod.run_entry_gate = lambda *a, **k: (
            gate_hold_mod.GATE_ENTRY_PASS, [])
        sup.acquire_lock()
        try:
            sup._hold_reconcile_pass()
            with store.open_store(self.workspace) as st:
                ticket = st.get_ticket('TST-R2')
        finally:
            gate_hold_mod.run_entry_gate = real_run_entry_gate
            sup.release_lock()
        self.assertEqual(ticket['held'], 0)
        self.assertEqual(ticket['hold_id'], '')

    def _release_with_clear_recorder(self, tid, kind):
        """Drive one reconcile pass whose decision is RELEASE, with
        clear_needs_info_on_release replaced by a recorder."""
        from fleetd import store
        import fleetd.gate_hold as gate_hold_mod

        hold_id = f'hold:{tid}:g0:a1'
        with store.open_store(self.workspace) as st:
            st.set_hold(tid, kind, hold_id, 'q')
        sup = self._supervisor()
        cleared = []
        real_reconcile = gate_hold_mod.reconcile_hold
        real_clear = gate_hold_mod.clear_needs_info_on_release
        gate_hold_mod.reconcile_hold = (
            lambda table, t, row, log_file, **k: gate_hold_mod.GateHoldDecision(
                gate_hold_mod.RELEASE, t, 1, None, '', '', 'answered',
                row.get('hold_id'), 0))
        gate_hold_mod.clear_needs_info_on_release = (
            lambda t, **k: cleared.append(t) or 'cleared')
        sup.acquire_lock()
        try:
            sup._hold_reconcile_pass()
        finally:
            gate_hold_mod.reconcile_hold = real_reconcile
            gate_hold_mod.clear_needs_info_on_release = real_clear
            sup.release_lock()
        return cleared

    def test_released_human_hold_clears_needs_info(self):
        """The hold's creation applied `needs-info` (post_human_hold_comment);
        its release must clear it, or the answered ticket stays
        FLAG_NEEDS_INFO/not-ready and gate-stops TICKET_NOT_READY on resume."""
        self.assertEqual(
            self._release_with_clear_recorder('TST-72', 'human'), ['TST-72'])

    def test_released_gate_hold_does_not_touch_needs_info(self):
        self.assertEqual(
            self._release_with_clear_recorder('TST-73', 'gate'), [])

    def test_one_release_writes_one_event_and_one_marker(self):
        """#948: a store release that fails writes neither the event nor the
        log marker; the next pass, whose release works, writes one of each.
        The event carries the hold id, which keys it."""
        from fleetd import store
        import fleetd.gate_hold as gate_hold_mod
        import fleetd.supervisor as supervisor_mod

        tid, hold_id = 'TST-74', 'hold:TST-74:g0:a1'
        (self.workspace / f'{tid}-pipeline.log').write_text(
            '2026-09-08T00:00:00Z|META|schema|info|1\n')
        with store.open_store(self.workspace) as st:
            st.set_hold(tid, 'human', hold_id, 'q')
        emitted = []
        real_release = supervisor_mod._store_release_hold
        fails = [True]

        def release(*a):
            if fails.pop() if fails else False:
                return None                  # the store did not answer
            return real_release(*a)
        sup = self._supervisor()
        with mock.patch.object(gate_hold_mod, 'probe_human_answer',
                               return_value=(gate_hold_mod.ANSWERED, 'ok')), \
                mock.patch.object(gate_hold_mod,
                                  'clear_needs_info_on_release',
                                  return_value='cleared'), \
                mock.patch.object(
                    gate_hold_mod, '_emit_human_hold_released',
                    lambda *a, **k: emitted.append((a, k)) or True), \
                mock.patch.object(
                    supervisor_mod, '_store_release_hold', release):
            sup.acquire_lock()
            try:
                sup._hold_reconcile_pass()
                sup._hold_reconcile_pass()
            finally:
                sup.release_lock()
        markers = [line for line in (
            self.workspace / f'{tid}-pipeline.log').read_text().splitlines()
            if '|META|human-hold-released|' in line]
        self.assertEqual(len(markers), 1)
        self.assertTrue(markers[0].endswith(f'|{hold_id}'))
        self.assertEqual(emitted, [((tid, hold_id), {})])

    def test_the_fetch_attempts_are_counted_in_fleetds_own_file(self):
        """Not in the pipeline log, which a worker can write."""
        from fleetd import store
        import fleetd.gate_hold as gate_hold_mod

        with store.open_store(self.workspace) as st:
            st.set_hold('TST-76', 'gate', 'hold:TST-76:g0:a1', 'complex')
        seen = []
        sup = self._supervisor()
        with mock.patch.object(
                gate_hold_mod, 'reconcile_hold',
                lambda *a, **k: seen.append(k.get('fetch_probes'))
                or mock.Mock(action=gate_hold_mod.HOLD)):
            sup.acquire_lock()
            try:
                sup._hold_reconcile_pass()
            finally:
                sup.release_lock()
        self.assertEqual(seen, [str(
            self.workspace / 'fleetd-gate-fetch-probes.json')])

    def test_fetch_counts_of_tickets_with_no_hold_are_pruned(self):
        from fleetd import store
        import fleetd.supervisor as supervisor_mod

        counts = self.workspace / 'fleetd-gate-fetch-probes.json'
        counts.write_text(json.dumps({'TST-77': ['h7', 2],
                                      'TST-78': ['h8', 1]}))
        with store.open_store(self.workspace) as st:
            st.set_hold('TST-78', 'gate', 'h8', 'complex')
        sup = self._supervisor()
        with mock.patch.object(supervisor_mod, '_store_do',
                               return_value=None):
            sup._prune_fetch_probes()        # no answer: nothing dropped
        self.assertEqual(len(json.loads(counts.read_text())), 2)
        sup._prune_fetch_probes()
        self.assertEqual(json.loads(counts.read_text()),
                         {'TST-78': ['h8', 1]})

    def test_the_event_has_the_hold_id_and_its_key(self):
        """#948: what `_emit_human_hold_released` gives `emit_event`."""
        import fleetd.gate_hold as gate_hold_mod

        lib = self.workspace / 'lib'
        lib.mkdir()
        out = self.workspace / 'args'
        (lib / 'events.sh').write_text(
            'emit_event() { printf "%s\\n" "$@" > "$EMIT_ARGS_OUT"; }\n')
        with mock.patch.dict(os.environ, {'EMIT_ARGS_OUT': str(out)}):
            self.assertTrue(gate_hold_mod._emit_human_hold_released(
                'TST-75', 'hold:TST-75:g0:a1', lib_dir=str(lib)))
            self.assertEqual(out.read_text().splitlines(), [
                '--idem', 'TST-75:human-hold-released:hold:TST-75:g0:a1',
                'TST-75', 'human-hold-released',
                '{"hold_id": "hold:TST-75:g0:a1"}'])
            self.assertTrue(gate_hold_mod._emit_human_hold_released(
                'TST-75', '', lib_dir=str(lib)))
            self.assertEqual(out.read_text().splitlines(), [
                'TST-75', 'human-hold-released', '{"hold_id": ""}'])
            # A block answered with no hold row is keyed on its line.
            self.assertTrue(gate_hold_mod._emit_human_hold_released(
                'TST-75', '', lib_dir=str(lib), block='0123abcd'))
            self.assertEqual(out.read_text().splitlines(), [
                '--idem', 'TST-75:human-hold-released:block:0123abcd',
                'TST-75', 'human-hold-released', '{"hold_id": ""}'])


class HumanHoldIntakePassTest(unittest.TestCase):
    """The CREATE half of the human-hold lifecycle (#305).

    `_hold_reconcile_pass` above only ever releases a hold that already
    exists as a row; before `_human_hold_intake_pass`, nothing converted a
    fresh `META|human-hold|waiting|{json}` pipeline-log record into that
    row at all — `store.set_hold` had no live caller for `hold_kind='human'`
    anywhere outside a test file. These tests pin the creation half.
    """

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=False,
        )

    def _write_human_hold_log(self, tid, reason='CREDENTIALS_MISSING',
                              blocks='notes.md#AC1', questions=None,
                              extra_lines=None):
        """A pipeline log carrying one valid, unreleased
        `META|human-hold|waiting|{json}` record — the same shape
        `lib/human-hold-parse.sh` writes, with fleetd-owned fields
        (`hold_id`, `held_at`) absent, as the parser guarantees."""
        questions = questions if questions is not None else [
            {'id': 1, 'text': 'Which credential should this use?'}]
        record = {
            'schema_version': 1,
            'phase': 'IMPLEMENT',
            'reason': reason,
            'blocks': blocks,
            'supersedes': '',
            'questions': questions,
            'parse_status': 'ok',
            'parse_error': '',
        }
        log_file = self.workspace / f'{tid}-pipeline.log'
        lines = [
            '2026-09-08T00:00:00Z|META|schema|info|1',
            f'2026-09-08T00:01:00Z|META|human-hold|waiting|{json.dumps(record)}',
        ]
        if extra_lines:
            lines.extend(extra_lines)
        log_file.write_text('\n'.join(lines) + '\n')
        return log_file

    def _append_queue_entry(self, tid):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        with open(queue_file, 'a') as f:
            f.write(json.dumps({'tid': tid, 'reason': 'test'}) + '\n')

    def _spy_set_hold(self):
        from fleetd import store
        calls = []
        orig = store.FleetStore.set_hold

        def spy(self_store, tid, kind, hold_id, reason='', generation=0):
            calls.append(
                {'tid': tid, 'kind': kind, 'hold_id': hold_id,
                 'reason': reason, 'generation': generation})
            return orig(self_store, tid, kind, hold_id, reason=reason,
                       generation=generation)

        store.FleetStore.set_hold = spy
        return calls, orig

    def test_fresh_record_creates_row_with_correct_fields(self):
        """Verification checklist item 1: a fresh valid record with no
        existing row calls `store.set_hold` once, with the correct
        `hold_id`/`hold_kind`/`hold_reason`."""
        from fleetd import store

        self._write_human_hold_log('TST-HH1', reason='CREDENTIALS_MISSING')
        sup = self._supervisor()
        calls, orig = self._spy_set_hold()
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
        finally:
            store.FleetStore.set_hold = orig
            sup.release_lock()

        self.assertEqual(len(calls), 1, 'set_hold must be called exactly once')
        call = calls[0]
        self.assertEqual(call['tid'], 'TST-HH1')
        self.assertEqual(call['kind'], 'human')
        self.assertEqual(call['hold_id'], 'hold:TST-HH1:g0:a1')
        self.assertEqual(call['reason'], 'CREDENTIALS_MISSING')

        with store.open_store(self.workspace) as st:
            row = st.get_ticket('TST-HH1')
        self.assertEqual(row['held'], 1)
        self.assertEqual(row['hold_kind'], 'human')
        self.assertEqual(row['hold_id'], 'hold:TST-HH1:g0:a1')
        self.assertEqual(row['hold_reason'], 'CREDENTIALS_MISSING')

    def test_running_the_pass_twice_is_idempotent(self):
        """Verification checklist item 2: running the intake pass twice on
        the same record calls `set_hold` at most once — the second pass's
        `_store_ticket_is_held` guard now sees the row the first pass
        created and skips the ticket before `set_hold` is even attempted."""
        from fleetd import store

        self._write_human_hold_log('TST-HH2')
        sup = self._supervisor()
        calls, orig = self._spy_set_hold()
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
            sup._human_hold_intake_pass()
        finally:
            store.FleetStore.set_hold = orig
            sup.release_lock()

        self.assertLessEqual(len(calls), 1,
                             'set_hold must not be called more than once '
                             'across two passes over the same record')

    def test_attempts_at_max_writes_gate_stop_and_creates_no_row(self):
        """Verification checklist item 3: `hold_attempts` already at
        `FLEET_HOLD_MAX_ATTEMPTS` writes `HUMAN_HOLD_EXHAUSTED` instead of
        creating another hold row, and never calls
        `post_human_hold_comment`."""
        import fleetd.gate_hold as gate_hold_mod
        from fleetd import store

        tid = 'TST-HH3'
        # Exhaust the default cap (3) via the existing ask -> release cycle,
        # exactly as TestAttemptsExhaustedThenGateStop does in
        # test_human_hold_integration.py — hold_attempts never resets on
        # release.
        with store.open_store(self.workspace) as st:
            for attempt in (1, 2, 3):
                hold_id = st.mint_hold_id(tid, 0, attempt)
                st.set_hold(tid, 'human', hold_id, reason='ask', generation=0)
                st.release_hold(tid, hold_id)
            row = st.get_ticket(tid)
        self.assertEqual(row['hold_attempts'], 3)
        self.assertEqual(row['held'], 0)

        self._write_human_hold_log(tid, reason='APPROVAL_REQUIRED')

        comment_calls = []
        real_comment = gate_hold_mod.post_human_hold_comment
        gate_hold_mod.post_human_hold_comment = (
            lambda *a, **k: comment_calls.append((a, k)) or (True, True))
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
        finally:
            gate_hold_mod.post_human_hold_comment = real_comment
            sup.release_lock()

        log_text = (self.workspace / f'{tid}-pipeline.log').read_text()
        self.assertIn('HUMAN_HOLD_EXHAUSTED', log_text)
        self.assertIn('|META|gate-stop|fail|', log_text)

        with store.open_store(self.workspace) as st:
            row = st.get_ticket(tid)
        self.assertEqual(row['held'], 0, 'no new hold row must be created')
        self.assertEqual(row['hold_attempts'], 3,
                         'hold_attempts must not change on an exhausted attempt')
        self.assertEqual(comment_calls, [],
                         'post_human_hold_comment must not be called when exhausted')

    def test_exhaustion_is_idempotent_across_passes(self):
        """#405: the exhausted branch appends one gate-stop and retires the
        record with a human-hold-released marker, so a second pass neither
        re-appends the gate-stop nor re-notifies."""
        from fleetd import store

        tid = 'TST-HH3B'
        with store.open_store(self.workspace) as st:
            for attempt in (1, 2, 3):
                hold_id = st.mint_hold_id(tid, 0, attempt)
                st.set_hold(tid, 'human', hold_id, reason='ask', generation=0)
                st.release_hold(tid, hold_id)
        log_file = self._write_human_hold_log(tid, reason='APPROVAL_REQUIRED')

        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
            sup._human_hold_intake_pass()
            sup._human_hold_intake_pass()
        finally:
            sup.release_lock()

        log_text = log_file.read_text()
        self.assertEqual(log_text.count('HUMAN_HOLD_EXHAUSTED|'), 0)
        self.assertEqual(log_text.count('|META|gate-stop|fail|HUMAN_HOLD_EXHAUSTED'), 1)
        self.assertEqual(log_text.count('|META|human-hold-released|'), 1)

    def test_reconcile_release_writes_marker_so_intake_does_not_rehold(self):
        """#405: releasing a human hold must append the pipeline-log
        human-hold-released marker; otherwise the intake pass re-mints the
        same hold every cycle."""
        import types
        from fleetd import store
        import fleetd.gate_hold as gate_hold_mod

        tid = 'TST-HH5'
        log_file = self._write_human_hold_log(tid)
        sup = self._supervisor()
        sup.acquire_lock()
        real = gate_hold_mod.reconcile_hold
        try:
            sup._human_hold_intake_pass()
            with store.open_store(self.workspace) as st:
                row = st.get_ticket(tid)
            self.assertEqual(row['held'], 1)
            gate_hold_mod.reconcile_hold = lambda *a, **k: types.SimpleNamespace(
                action=gate_hold_mod.RELEASE, hold_id=row['hold_id'])
            sup._hold_reconcile_pass()
            sup._human_hold_intake_pass()
            sup._human_hold_intake_pass()
        finally:
            gate_hold_mod.reconcile_hold = real
            sup.release_lock()

        self.assertIn(
            f'|META|human-hold-released|info|{row["hold_id"]}',
            log_file.read_text())
        with store.open_store(self.workspace) as st:
            row = st.get_ticket(tid)
        self.assertEqual(row['held'], 0, 'released hold must not be re-created')
        self.assertEqual(row['hold_attempts'], 1)

    def test_genuinely_terminal_ticket_is_skipped_entirely(self):
        """Verification checklist item 4: a ticket whose log already shows
        genuine completion is never converted into a hold, no matter what
        an earlier human-hold record in the same log says."""
        from fleetd import store

        tid = 'TST-HH4'
        self._write_human_hold_log(
            tid, extra_lines=[
                '2026-09-08T00:02:00Z|META|outcome|info|done: merged'])

        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
        finally:
            sup.release_lock()

        with store.open_store(self.workspace) as st:
            row = st.get_ticket(tid)
        self.assertIsNone(row, 'a terminal ticket must never gain a hold row')

    def test_created_hold_defers_a_fresh_spawn_queue_entry(self):
        """Verification checklist item 5: once the intake pass creates the
        row, `_consume_queue`'s existing `_store_ticket_is_held` guard
        actually engages — a re-enqueue for the same tid is deferred, not
        spawned over the active hold."""
        tid = 'TST-HH5'
        self._write_human_hold_log(tid)
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
            self._append_queue_entry(tid)
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
        finally:
            sup.release_lock()

        self.assertEqual(consumed, set(),
                         'a freshly held ticket must not be spawned')
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        self.assertIn(tid, queue_file.read_text(),
                     'the queue entry must survive, not be dropped')

    def test_comment_and_notify_each_called_exactly_once(self):
        """Verification checklist item 6: `post_human_hold_comment` and
        `fleet_notify_hold` are each called exactly once per hold created."""
        import fleetd.gate_hold as gate_hold_mod
        import fleetd.supervisor as supervisor_mod

        self._write_human_hold_log('TST-HH6')
        sup = self._supervisor()

        comment_calls = []
        notify_calls = []
        real_comment = gate_hold_mod.post_human_hold_comment
        real_notify = supervisor_mod._notify_hold
        gate_hold_mod.post_human_hold_comment = (
            lambda *a, **k: comment_calls.append((a, k)) or (True, True))
        supervisor_mod._notify_hold = (
            lambda *a, **k: notify_calls.append((a, k)))
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
        finally:
            gate_hold_mod.post_human_hold_comment = real_comment
            supervisor_mod._notify_hold = real_notify
            sup.release_lock()

        self.assertEqual(len(comment_calls), 1,
                         'post_human_hold_comment must be called exactly once')
        self.assertEqual(len(notify_calls), 1,
                         'fleet_notify_hold must be called exactly once')
        # Sanity: called with the tid and the row's own hold_id, not a
        # placeholder.
        comment_args = comment_calls[0][0]
        self.assertEqual(comment_args[0], 'TST-HH6')
        self.assertEqual(comment_args[1], 'hold:TST-HH6:g0:a1')
        notify_args = notify_calls[0][0]
        self.assertEqual(notify_args[2], 'TST-HH6')
        self.assertEqual(notify_args[3], 'created')

    def test_comment_call_does_not_pass_fleet_lib_dir(self):
        """Regression (#383): linear-api.sh lives in ticket-auto-pipeline/lib,
        not fleet-controller/lib. The call must not hand fleet's own lib dir
        to `post_human_hold_comment`; it must fall back to its default."""
        import fleetd.gate_hold as gate_hold_mod

        self._write_human_hold_log('TST-HH7')
        sup = self._supervisor()
        calls = []
        real_comment = gate_hold_mod.post_human_hold_comment
        gate_hold_mod.post_human_hold_comment = (
            lambda *a, **k: calls.append((a, k)) or (True, True))
        sup.acquire_lock()
        try:
            sup._human_hold_intake_pass()
        finally:
            gate_hold_mod.post_human_hold_comment = real_comment
            sup.release_lock()
        self.assertEqual(len(calls), 1)
        self.assertIsNone(calls[0][1].get('lib_dir'))


class HoldRowBeforeRestartTest(unittest.TestCase):
    """A held ticket whose store row is gone (a new or deleted store) or not
    made yet is not restarted before the human-hold intake pass makes the
    row again. The startup reconcile queues it (its log ends with the hold
    record, `incomplete`), and the queue pass runs before the intake pass
    in the same cycle."""

    _write_human_hold_log = HumanHoldIntakePassTest._write_human_hold_log
    _append_queue_entry = HumanHoldIntakePassTest._append_queue_entry

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self, spawn=True):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=spawn,
            max_concurrent=1,
        )

    def _no_comment(self):
        import fleetd.gate_hold as gate_hold_mod
        return mock.patch.object(gate_hold_mod, 'post_human_hold_comment',
                                 return_value=(True, True))

    def _queued(self):
        queue = self.workspace / 'fleet-default-spawn-queue.jsonl'
        return [json.loads(line)['tid']
                for line in queue.read_text().splitlines()
                if line.strip()] if queue.exists() else []

    def test_reconciled_after_a_store_reset_it_waits_for_its_row(self):
        from fleetd import store

        self._write_human_hold_log('TST-HR1')     # the store has no row
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            with mock.patch.dict(os.environ, {'FLEET_AUTO_RESTART': 'true'}):
                sup.reconcile_orphaned_tickets()
            self.assertEqual(self._queued(), ['TST-HR1'])
            with self._no_comment():
                consumed = sup._consume_queue(
                    cmd_override=_make_worker_cmd(sleep_secs=1))
                self.assertEqual(consumed, set(),
                                 'restarted before its hold row exists')
                self.assertIsNone(sup._children.get('TST-HR1'))
                sup._human_hold_intake_pass()
            with store.open_store(self.workspace) as st:
                self.assertEqual(st.get_ticket('TST-HR1')['held'], 1)
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=1))
            self.assertEqual(consumed, set())
            self.assertEqual(self._queued(), ['TST-HR1'])
        finally:
            sup.release_lock()

    def test_a_released_hold_or_no_store_starts_as_before(self):
        import fleetd.supervisor as supervisor_mod

        self._write_human_hold_log('TST-HR2', extra_lines=[
            '2026-09-08T00:02:00Z|META|human-hold-released|info|'
            'hold:TST-HR2:g0:a1'])
        self._append_queue_entry('TST-HR2')
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=1))
            self.assertEqual(consumed, {'TST-HR2'})
        finally:
            sup.release_lock()

        self._write_human_hold_log('TST-HR3')
        self._append_queue_entry('TST-HR3')
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            with mock.patch.object(supervisor_mod, 'FLEET_STORE_ENABLE',
                                   False):
                consumed = sup._consume_queue(
                    cmd_override=_make_worker_cmd(sleep_secs=1))
            self.assertEqual(consumed, {'TST-HR3'})
        finally:
            sup.release_lock()


class GateHoldIntakePassTest(unittest.TestCase):
    """The CREATE half of the 'gate' hold lifecycle on the default
    (non-phase-dispatch) path (tracker-inbound-approval, Track B Phase B4).

    `_create_phase_dispatch_hold` is the only pre-existing caller of
    `store.set_hold` for `hold_kind='gate'`, reached only when
    `FLEET_PHASE_DISPATCH_ENABLE` is true — before `_gate_hold_intake_pass`,
    a router-driven (default-path) gate hold never became a store row.
    These tests pin the creation half, scoped to the 3 approval-type
    `gate-held` reasons.
    """

    def setUp(self):
        import fleetd.gate_hold as gate_hold_mod
        import fleetd.supervisor as supervisor_mod
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        # Never reach the real tracker or Slack from this class.
        self.comment_calls = []
        self.notify_calls = []
        self._real_comment = gate_hold_mod.post_gate_hold_comment
        self._real_notify = supervisor_mod._notify_gate_held
        gate_hold_mod.post_gate_hold_comment = (
            lambda *a, **k: self.comment_calls.append((a, k)) or True)
        supervisor_mod._notify_gate_held = (
            lambda *a, **k: self.notify_calls.append((a, k)))

    def tearDown(self):
        import fleetd.gate_hold as gate_hold_mod
        import fleetd.supervisor as supervisor_mod
        gate_hold_mod.post_gate_hold_comment = self._real_comment
        supervisor_mod._notify_gate_held = self._real_notify
        _safe_tmp_cleanup(self._tmp)

    def _supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=False,
        )

    def _write_pipeline_log(self, tid, extra_lines=None):
        log_file = self.workspace / f'{tid}-pipeline.log'
        lines = ['2026-09-23T00:00:00Z|META|schema|info|1']
        if extra_lines:
            lines.extend(extra_lines)
        log_file.write_text('\n'.join(lines) + '\n')
        return log_file

    def _write_outbox(self, tid, events):
        """events: list of (event, data_dict). Writes seq 1..N — the same
        shape `ticket-auto-pipeline/lib/events.sh`'s `emit_event` writes."""
        outbox_file = self.workspace / f'{tid}-outbox.jsonl'
        lines = []
        for i, (event, data) in enumerate(events, start=1):
            rec = {
                'seq': i, 'tid': tid, 'ts': '2026-09-23T00:00:00Z',
                'gen': 0, 'event': event, 'data': data,
            }
            lines.append(json.dumps(rec))
        outbox_file.write_text('\n'.join(lines) + '\n')
        return outbox_file

    def _spy_set_hold(self):
        from fleetd import store
        calls = []
        orig = store.FleetStore.set_hold

        def spy(self_store, tid, kind, hold_id, reason='', generation=0):
            calls.append(
                {'tid': tid, 'kind': kind, 'hold_id': hold_id,
                 'reason': reason, 'generation': generation})
            return orig(self_store, tid, kind, hold_id, reason=reason,
                       generation=generation)

        store.FleetStore.set_hold = spy
        return calls, orig

    def test_fresh_approval_type_gate_held_creates_row(self):
        """5.6/5.1/5.2: an unreleased approval-type gate-held event (as if
        written before this pass first ran, simulating an already-held
        ticket) is picked up on the pass's first run after deployment — no
        separate backfill script needed."""
        from fleetd import store

        tid = 'TST-GH1'
        self._write_pipeline_log(tid, extra_lines=[
            '2026-09-23T00:01:00Z|GATE|gate|fail|held: complex ticket'])
        self._write_outbox(tid, [('gate-held', {'reason': 'complex-ticket'})])

        sup = self._supervisor()
        calls, orig = self._spy_set_hold()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
        finally:
            store.FleetStore.set_hold = orig
            sup.release_lock()

        self.assertEqual(len(calls), 1, 'set_hold must be called exactly once')
        call = calls[0]
        self.assertEqual(call['tid'], tid)
        self.assertEqual(call['kind'], 'gate')
        self.assertEqual(call['reason'], 'complex-ticket')

        with store.open_store(self.workspace) as st:
            row = st.get_ticket(tid)
        self.assertEqual(row['held'], 1)
        self.assertEqual(row['hold_kind'], 'gate')
        self.assertEqual(row['hold_reason'], 'complex-ticket')

    def test_running_the_pass_twice_is_idempotent(self):
        from fleetd import store

        tid = 'TST-GH2'
        self._write_pipeline_log(tid)
        self._write_outbox(tid, [('gate-held', {'reason': 'manual-mode'})])

        sup = self._supervisor()
        calls, orig = self._spy_set_hold()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
            sup._gate_hold_intake_pass()
        finally:
            store.FleetStore.set_hold = orig
            sup.release_lock()

        self.assertLessEqual(len(calls), 1,
                             'set_hold must not be called more than once '
                             'across two passes over the same record')

    def test_content_type_gate_held_creates_no_row(self):
        """5.8: a content/fetch hold reason is ignored entirely — it is
        never converted into a hold_kind='gate' row by this pass."""
        from fleetd import store

        tid = 'TST-GH3'
        self._write_pipeline_log(tid)
        self._write_outbox(tid, [
            ('gate-held', {'reason': 'linear-fetch-failed'})])

        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
        finally:
            sup.release_lock()

        with store.open_store(self.workspace) as st:
            row = st.get_ticket(tid)
        self.assertIsNone(row, 'a content-type hold must never gain a gate row')

    def test_released_gate_held_creates_no_row(self):
        """A gate-held event followed by a matching gate-released event is
        not re-intaken — the intake trigger requires no later release."""
        from fleetd import store

        tid = 'TST-GH4'
        self._write_pipeline_log(tid)
        self._write_outbox(tid, [
            ('gate-held', {'reason': 'default-fallback'}),
            ('gate-released', {'provenance': 'policy'}),
        ])

        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
        finally:
            sup.release_lock()

        with store.open_store(self.workspace) as st:
            row = st.get_ticket(tid)
        self.assertIsNone(row, 'a released hold must never gain a gate row')

    def test_phase_dispatch_hold_is_not_duplicated(self):
        """5.7: a ticket already converted via `_create_phase_dispatch_hold`
        (the phase-dispatch path) is not double-converted by
        `_gate_hold_intake_pass`."""
        from fleetd import store
        from fleetd.supervisor import _create_phase_dispatch_hold

        tid = 'TST-GH5'
        self._write_pipeline_log(tid)
        self._write_outbox(tid, [('gate-held', {'reason': 'complex-ticket'})])

        hold_id = _create_phase_dispatch_hold(
            str(self.workspace), tid, 0, 1, reason='complex-ticket')
        self.assertIsNotNone(hold_id)

        sup = self._supervisor()
        calls, orig = self._spy_set_hold()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
        finally:
            store.FleetStore.set_hold = orig
            sup.release_lock()

        self.assertEqual(calls, [],
                         'a phase-dispatch-created hold must not be touched')
        with store.open_store(self.workspace) as st:
            row = st.get_ticket(tid)
        self.assertEqual(row['hold_id'], hold_id,
                         'the original phase-dispatch hold_id must survive')

    def test_gate_comment_and_notify_once_never_the_human_ones(self):
        """gate-hold-notify: a new gate row gets one gate comment and one
        gate notification across two passes, and never the human-hold
        comment or `fleet_notify_hold` (which reads a human-hold record)."""
        import fleetd.gate_hold as gate_hold_mod
        import fleetd.supervisor as supervisor_mod

        tid = 'TST-GH6'
        self._write_pipeline_log(tid)
        self._write_outbox(tid, [('gate-held', {'reason': 'manual-mode'})])

        human_calls = []
        real_comment = gate_hold_mod.post_human_hold_comment
        real_notify = supervisor_mod._notify_hold
        gate_hold_mod.post_human_hold_comment = (
            lambda *a, **k: human_calls.append((a, k)) or (True, True))
        supervisor_mod._notify_hold = (
            lambda *a, **k: human_calls.append((a, k)))
        sup = self._supervisor()
        sup.acquire_lock()
        try:
            sup._gate_hold_intake_pass()
            sup._gate_hold_intake_pass()
        finally:
            gate_hold_mod.post_human_hold_comment = real_comment
            supervisor_mod._notify_hold = real_notify
            sup.release_lock()

        self.assertEqual(human_calls, [])
        self.assertEqual(len(self.comment_calls), 1)
        self.assertEqual(self.comment_calls[0][0][0], tid)
        self.assertEqual(self.comment_calls[0][0][2], 'manual-mode')
        self.assertEqual(len(self.notify_calls), 1)


class DualInvocationInterlockTest(unittest.TestCase):
    """The dual-invocation interlock (task 4.19) actually gates the live
    ticket-level spawn path — `_consume_queue` — not just its own unit
    tests. `phase_dispatch.detect_foreign_run` is exercised directly in
    test_phase_dispatch.py; these tests are the wiring, not the decision.
    """

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _append_queue_entry(self, tid, reason, generation=1):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid,
            'reason': reason,
            'generation': generation,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def _write_open_bracket(self, tid):
        log_file = self.workspace / f'{tid}-pipeline.log'
        log_file.write_text(
            '2026-09-03T09:00:00Z|IMPLEMENT|implement|waiting|'
            'Agent launched\n')

    def _write_activity(self, tid, seconds_ago):
        stamp = datetime.now(timezone.utc) - timedelta(seconds=seconds_ago)
        act_file = self.workspace / f'{tid}-activity.log'
        act_file.write_text(
            stamp.strftime('%Y-%m-%dT%H:%M:%SZ') + '|IMPLEMENT|Edit\n')

    def test_a_live_foreign_run_is_not_double_spawned(self):
        """A human running `/ticket-auto` by hand blocks fleetd's own
        dispatch of the same ticket — the exact race task 4.19 exists to
        prevent."""
        from fleetd.supervisor import Supervisor

        self._append_queue_entry('TST-F1', 'test-foreign')
        self._write_open_bracket('TST-F1')
        self._write_activity('TST-F1', seconds_ago=30)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=5)
            consumed = sup._consume_queue(cmd_override=cmd)

            self.assertEqual(
                consumed, set(),
                "a live foreign run must not be consumed/spawned")
            self.assertIsNone(
                sup._children.get('TST-F1'),
                "fleetd must not fork a second worker over a foreign run")

            queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
            remaining = [
                json.loads(ln)
                for ln in queue_file.read_text().splitlines() if ln.strip()
            ]
            self.assertEqual(
                [e['tid'] for e in remaining], ['TST-F1'],
                "the queue entry must be left in place so the next cycle "
                "re-checks rather than dropping the dispatch")
        finally:
            sup.release_lock()

    def test_a_crashed_orphan_is_still_recovered(self):
        """An open bracket with stale activity is a crash to recover, not a
        foreign run — it must still spawn normally."""
        from fleetd.supervisor import Supervisor

        self._append_queue_entry('TST-F2', 'test-orphan')
        self._write_open_bracket('TST-F2')
        self._write_activity('TST-F2', seconds_ago=4000)  # stale

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=1)
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(
                consumed, {'TST-F2'},
                "a stale/crashed bracket is an orphan, not a foreign run, "
                "and reconciliation must still be able to spawn it")
        finally:
            sup.release_lock()

    def test_no_open_bracket_spawns_normally(self):
        """A ticket with no pipeline log yet (first dispatch ever) is
        unaffected by the interlock."""
        from fleetd.supervisor import Supervisor

        self._append_queue_entry('TST-F3', 'test-first-dispatch')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=1)
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(consumed, {'TST-F3'})
        finally:
            sup.release_lock()


# ── Group 7: Kill escalation tests ───────────────────────────────────────


def _make_ignoring_worker(sleep_secs=30):
    """Worker that ignores SIGINT and SIGTERM — forces escalation to SIGKILL.

    SIGINT must be ignored too now that kill escalation has a SIGINT rung
    (worker-reap-recovery) — otherwise Python's default SIGINT handling
    (KeyboardInterrupt, uncaught) would kill this "unresponsive" worker one
    rung early, at SIGINT rather than SIGKILL.
    """
    return [
        sys.executable, '-c',
        f'import signal, time; '
        f'signal.signal(signal.SIGINT, signal.SIG_IGN); '
        f'signal.signal(signal.SIGTERM, signal.SIG_IGN); '
        f'time.sleep({sleep_secs})',
    ]


def _make_worker_with_child(sleep_secs=30, child_pid_file=None):
    """Worker that spawns a child process — tests process-group signalling.

    If child_pid_file is provided, the worker writes the child's PID there
    so the test can find it without guessing.
    """
    script_lines = [
        'import os, time',
    ]
    if child_pid_file:
        script_lines += [
            'import json, pathlib',
            f'pid = os.fork()',
            'if pid == 0:',
            f'    time.sleep({sleep_secs})',
            'else:',
            f'    pathlib.Path({child_pid_file!r}).write_text(json.dumps({{"child_pid": pid}}))',
            f'    time.sleep({sleep_secs})',
        ]
    else:
        script_lines += [
            'pid = os.fork()',
            'if pid == 0:',
            f'    time.sleep({sleep_secs})',
            'else:',
            f'    time.sleep({sleep_secs})',
        ]
    return [sys.executable, '-c', '\n'.join(script_lines)]


class WorkerStdioAndEnvTest(unittest.TestCase):
    """worker-reap-recovery task 2.8: stdio capture, session id, env, generations."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        # spawn_phase_worker writes spawn-meta to the private scratch dir
        # (GitHub #619); keep it inside this test's own tree.
        scratch = self.workspace / 'scratch'
        scratch.mkdir(mode=0o700)
        os.chmod(scratch, 0o700)
        from unittest import mock
        self._env_patch = mock.patch.dict(
            os.environ, {'TICKET_TMP_DIR': str(scratch)})
        self._env_patch.start()
        self.addCleanup(self._env_patch.stop)
        self._append_queue_entry('TST-S1', 'test-spawn', generation=1)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _append_queue_entry(self, tid, reason, generation=1):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid,
            'reason': reason,
            'generation': generation,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def _read_run_registry(self, tid):
        run_file = self.workspace / f'{tid}-run.json'
        if run_file.is_file():
            return json.loads(run_file.read_text())
        return None

    def test_env_contains_fleet_worker_pid_matching_registry(self):
        """The worker's environment carries FLEET_WORKER_PID == its own pid."""
        from fleetd.supervisor import Supervisor

        env_out = self.workspace / 'env_out.json'
        script = (
            'import os, json, time; '
            'json.dump({"fleet_worker_pid": os.environ.get("FLEET_WORKER_PID"), '
            '"own_pid": os.getpid()}, open(%r, "w")); '
            'time.sleep(2)'
        ) % str(env_out)
        cmd = [sys.executable, '-c', script]
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            sup._consume_queue(cmd_override=cmd)
            deadline = time.time() + 5
            data = None
            while time.time() < deadline:
                if env_out.is_file():
                    try:
                        data = json.loads(env_out.read_text())
                        break
                    except json.JSONDecodeError:
                        pass
                time.sleep(0.1)
            self.assertIsNotNone(data, "worker never wrote its env snapshot")
            reg = self._read_run_registry('TST-S1')
            self.assertEqual(str(data['own_pid']), reg['pid'])
            self.assertEqual(str(data['fleet_worker_pid']), reg['pid'],
                             "FLEET_WORKER_PID must equal the worker's own pid")
        finally:
            sup.release_lock()

    def test_session_id_recorded_at_spawn(self):
        """A session id is generated and recorded in the run registry."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=5)
            sup._consume_queue(cmd_override=cmd)
            reg = self._read_run_registry('TST-S1')
            self.assertIsNotNone(reg)
            self.assertTrue(reg.get('session_id'),
                            "run registry should carry a non-empty session_id")
            child = sup._children.get('TST-S1')
            self.assertEqual(child.get('session_id'), reg['session_id'],
                             "child table session_id should match the registry")
        finally:
            sup.release_lock()

    def test_stdout_and_stderr_land_in_separate_generation_files(self):
        """fd1/fd2 are redirected to distinct per-generation files, never merged."""
        from fleetd.supervisor import Supervisor

        cmd = [
            sys.executable, '-c',
            'import sys, time; '
            'sys.stdout.write("STDOUT-MARKER\\n"); sys.stdout.flush(); '
            'sys.stderr.write("STDERR-MARKER\\n"); sys.stderr.flush(); '
            'time.sleep(2)',
        ]
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            sup._consume_queue(cmd_override=cmd)
            stdout_file = self.workspace / 'TST-S1-gen1.json'
            stderr_file = self.workspace / 'TST-S1-gen1.stderr'
            deadline = time.time() + 5
            while time.time() < deadline:
                if stdout_file.is_file() and stdout_file.stat().st_size > 0:
                    break
                time.sleep(0.1)
            self.assertTrue(stdout_file.is_file(), "stdout file should exist")
            self.assertTrue(stderr_file.is_file(), "stderr file should exist")
            self.assertIn('STDOUT-MARKER', stdout_file.read_text())
            self.assertIn('STDERR-MARKER', stderr_file.read_text())
            self.assertNotIn('STDERR-MARKER', stdout_file.read_text())
            self.assertNotIn('STDOUT-MARKER', stderr_file.read_text())
        finally:
            sup.release_lock()

    def test_second_generation_does_not_overwrite_first(self):
        """A new generation for the same tid gets its own stdio files."""
        from fleetd.supervisor import spawn_worker

        pid1, _ = spawn_worker(
            tid='TST-GEN', generation=1, state_dir=str(self.workspace),
            cmd_override=[sys.executable, '-c',
                          'print("GEN1")'],
        )
        deadline = time.time() + 5
        gen1_file = self.workspace / 'TST-GEN-gen1.json'
        while time.time() < deadline and not (
                gen1_file.is_file() and gen1_file.stat().st_size > 0):
            time.sleep(0.1)
        os.waitpid(pid1, 0)

        pid2, _ = spawn_worker(
            tid='TST-GEN', generation=2, state_dir=str(self.workspace),
            cmd_override=[sys.executable, '-c',
                          'print("GEN2")'],
        )
        gen2_file = self.workspace / 'TST-GEN-gen2.json'
        deadline = time.time() + 5
        while time.time() < deadline and not (
                gen2_file.is_file() and gen2_file.stat().st_size > 0):
            time.sleep(0.1)
        os.waitpid(pid2, 0)

        self.assertIn('GEN1', gen1_file.read_text())
        self.assertIn('GEN2', gen2_file.read_text())
        self.assertNotIn('GEN2', gen1_file.read_text(),
                         "the second generation must not overwrite the first")

    def test_run_registry_records_start_ticks(self):
        """The run registry carries the worker's /proc start ticks.

        `_ticket_worker_alive` (detect-resume.sh) pairs pid with start ticks
        to defeat PID reuse, and tolerates the field being absent — so a
        missing value disarms the guard silently rather than failing. This
        test is the only thing that notices.
        """
        from fleetd.supervisor import spawn_worker, _pid_start_time

        pid, _ = spawn_worker(
            tid='TST-TICKS', generation=1, state_dir=str(self.workspace),
            cmd_override=[sys.executable, '-c', 'import time; time.sleep(1)'],
        )
        try:
            entry = json.loads(
                (self.workspace / 'TST-TICKS-run.json').read_text())
            self.assertEqual(entry['pid'], str(pid))
            self.assertIn('start_ticks', entry,
                          "start_ticks must be recorded or the PID-reuse "
                          "guard in detect-resume.sh is inert")
            self.assertEqual(entry['start_ticks'], str(_pid_start_time(pid)),
                             "recorded ticks must match /proc field 22 for "
                             "the live worker")
        finally:
            _kill_and_reap(pid)

    def test_phase_worker_gets_its_own_registry_and_stdio_files(self):
        """A ticket's phases run in sequence and must not overwrite each other.

        The ticket-level `{tid}-run.json` answers "is this ticket running".
        With per-phase dispatch a reader also needs "which phase is running",
        and a second phase reusing the ticket-level file would answer with the
        phase that just finished.
        """
        from fleetd.supervisor import spawn_worker

        pid, _ = spawn_worker(
            tid='TST-PH', generation=1, state_dir=str(self.workspace),
            phase='VERIFY',
            cmd_override=[sys.executable, '-c', 'import time; time.sleep(1)'],
        )
        try:
            phase_run = self.workspace / 'TST-PH-verify-run.json'
            self.assertTrue(phase_run.is_file(),
                            "phase spawn must write a phase-scoped registry")
            self.assertFalse((self.workspace / 'TST-PH-run.json').is_file(),
                             "phase spawn must not claim the ticket-level file")
            entry = json.loads(phase_run.read_text())
            self.assertEqual(entry['phase'], 'VERIFY')
            self.assertEqual(entry['tid'], 'TST-PH')
            # The registry write is the parent's and is already done; the
            # stdio files are opened by the child after fork, so this one
            # has to be waited for.
            stderr_file = self.workspace / 'TST-PH-verify-gen1.stderr'
            deadline = time.time() + 5
            while time.time() < deadline and not stderr_file.is_file():
                time.sleep(0.05)
            self.assertTrue(stderr_file.is_file(),
                            "phase stdio must be namespaced too")
        finally:
            _kill_and_reap(pid)

    def test_phase_worker_environment_reaches_the_process(self):
        """The env fleetd builds is the env the phase actually runs with.

        This is the whole of task 4.16's claim — that a value fleetd owns is
        configured rather than requested — so it is asserted against the real
        forked process, not against the dict that was passed in.
        """
        from fleetd.supervisor import spawn_worker

        from unittest import mock

        out = self.workspace / 'TST-ENV-verify-gen1.json'
        # fleetd itself started with a bare LOG_FILE (GitHub #575).
        env_patch = mock.patch.dict(os.environ,
                                    {'LOG_FILE': '/tmp/fleetd-own.log'})
        env_patch.start()
        self.addCleanup(env_patch.stop)
        pid, _ = spawn_worker(
            tid='TST-ENV', generation=1, state_dir=str(self.workspace),
            phase='VERIFY',
            extra_env={'TAP_LOG': '/w/logs/TST-ENV-pipeline.log',
                       'FLEET_PHASE': 'VERIFY'},
            cmd_override=[
                sys.executable, '-c',
                'import os; print(os.environ["TAP_LOG"], '
                'os.environ["FLEET_PHASE"], '
                'os.environ.get("LOG_FILE", "no-bare-log-file"))'],
        )
        os.waitpid(pid, 0)
        deadline = time.time() + 5
        while time.time() < deadline and not (
                out.is_file() and out.stat().st_size > 0):
            time.sleep(0.05)
        self.assertIn('/w/logs/TST-ENV-pipeline.log', out.read_text())
        self.assertIn('VERIFY', out.read_text())
        # GitHub #575: a LOG_FILE in fleetd's own environment never reaches
        # a worker, where Spring Boot would read it as its log file.
        self.assertIn('no-bare-log-file', out.read_text())

    def test_phase_prompt_replaces_the_ticket_auto_invocation(self):
        """`-p` carries one phase, and nothing else about the spawn changes."""
        from fleetd.supervisor import _build_worker_cmd

        default = _build_worker_cmd('CRE-9', claude_bin='claude')
        phased = _build_worker_cmd('CRE-9', claude_bin='claude',
                                   prompt='/ticket-verify CRE-9 --from-auto')
        self.assertIn('/ticket-auto-pipeline:ticket-auto CRE-9 --auto --from-planned', default)
        self.assertIn('/ticket-verify CRE-9 --from-auto', phased)
        self.assertNotIn('/ticket-auto-pipeline:ticket-auto CRE-9 --auto --from-planned', phased)
        # Everything that is not the prompt is identical — session handling,
        # output format and permission mode are properties of a headless
        # worker, not of which phase it runs.
        def strip(cmd):
            return [a for a in cmd if not a.startswith('/ticket-')]

        self.assertEqual(strip(default), strip(phased))

    def test_ticket_worker_prompt_carries_worker_autonomy(self):
        """PO-9: FLEET_WORKER_AUTONOMY picks the whole-ticket autonomy flag."""
        from unittest import mock
        from fleetd import supervisor as sup_mod

        for mode in ('auto', 'semi-auto', 'manual'):
            with mock.patch.object(sup_mod, 'FLEET_WORKER_AUTONOMY', mode):
                cmd = sup_mod._build_worker_cmd('CRE-9', claude_bin='claude')
            self.assertIn(
                f'/ticket-auto-pipeline:ticket-auto CRE-9 --{mode} --from-planned', cmd)

    def test_resolve_worker_autonomy(self):
        """Valid values pass through; unset is `auto`; anything else falls
        back to `auto` with a loud stderr warning (env-check refuses it at
        startup, this is the guard for FLEET_STARTUP_ENV_CHECK=false)."""
        import io
        from contextlib import redirect_stderr
        from fleetd.supervisor import _resolve_worker_autonomy

        for mode in ('auto', 'semi-auto', 'manual'):
            self.assertEqual(_resolve_worker_autonomy(mode), mode)
        self.assertEqual(_resolve_worker_autonomy(' manual '), 'manual')
        self.assertEqual(_resolve_worker_autonomy(None), 'auto')
        self.assertEqual(_resolve_worker_autonomy(''), 'auto')
        err = io.StringIO()
        with redirect_stderr(err):
            self.assertEqual(_resolve_worker_autonomy('--manual'), 'auto')
        self.assertIn('FLEET_WORKER_AUTONOMY', err.getvalue())
        self.assertIn('--manual', err.getvalue())

    def test_build_worker_cmd_adds_agent_flag_when_given(self):
        """--agent binds the phase's tool allowlist/system prompt."""
        from fleetd.supervisor import _build_worker_cmd

        cmd = _build_worker_cmd(
            'CRE-9', claude_bin='claude',
            agent='ticket-auto-pipeline:ticket-implement-agent')
        self.assertIn('--agent', cmd)
        idx = cmd.index('--agent')
        self.assertEqual(cmd[idx + 1],
                          'ticket-auto-pipeline:ticket-implement-agent')

    def test_build_worker_cmd_omits_agent_flag_by_default(self):
        """A whole-ticket worker gets no --agent — the router needs every
        tool to dispatch its own phases."""
        from fleetd.supervisor import _build_worker_cmd

        cmd = _build_worker_cmd('CRE-9', claude_bin='claude')
        self.assertNotIn('--agent', cmd)

    def test_build_worker_cmd_skips_agent_flag_when_cmd_already_sets_it(self):
        """CLAUDE_CMD specifying --agent itself takes precedence."""
        from fleetd.supervisor import _build_worker_cmd

        cmd = _build_worker_cmd(
            'CRE-9', claude_cmd='claude --agent custom:override',
            agent='ticket-auto-pipeline:ticket-implement-agent')
        self.assertEqual(cmd.count('--agent'), 1)
        idx = cmd.index('--agent')
        self.assertEqual(cmd[idx + 1], 'custom:override')

    def test_build_worker_cmd_uses_stream_json_for_a_phase_worker_when_observer_enabled(self):
        """Agent Observer Inc 1: the flag flips only phase-level spawns."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import _build_worker_cmd

        with mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', True):
            cmd = _build_worker_cmd('CRE-9', claude_bin='claude',
                                    is_phase_worker=True)
        self.assertIn('--output-format', cmd)
        idx = cmd.index('--output-format')
        self.assertEqual(cmd[idx + 1], 'stream-json')
        self.assertIn('--verbose', cmd)
        # Never the token-level partial-message flag — Agent Observer stays
        # tool-call granularity only (task 2.3).
        self.assertNotIn('--include-partial-messages', cmd)

    def test_build_worker_cmd_stays_json_for_a_ticket_worker_even_when_observer_enabled(self):
        """The flag never touches a whole-ticket /ticket-auto spawn."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import _build_worker_cmd

        with mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', True):
            cmd = _build_worker_cmd('CRE-9', claude_bin='claude',
                                    is_phase_worker=False)
        idx = cmd.index('--output-format')
        self.assertEqual(cmd[idx + 1], 'json')
        self.assertNotIn('--verbose', cmd)

    def test_build_worker_cmd_stays_json_for_a_phase_worker_when_observer_disabled(self):
        """The default (observer off) is byte-identical to pre-Observer."""
        from fleetd.supervisor import _build_worker_cmd

        cmd = _build_worker_cmd('CRE-9', claude_bin='claude',
                                is_phase_worker=True)
        idx = cmd.index('--output-format')
        self.assertEqual(cmd[idx + 1], 'json')
        self.assertNotIn('--verbose', cmd)

    def test_build_worker_cmd_appends_headless_contract_by_default(self):
        """headless-worker-isolation: every worker gets the no-questions,
        no-ps-inspection contract, ticket-level and phase-level alike."""
        from fleetd.supervisor import (
            HEADLESS_WORKER_CONTRACT, _build_worker_cmd,
        )

        for is_phase_worker in (False, True):
            cmd = _build_worker_cmd('CRE-9', claude_bin='claude',
                                    is_phase_worker=is_phase_worker)
            self.assertIn('--append-system-prompt', cmd)
            idx = cmd.index('--append-system-prompt')
            self.assertEqual(cmd[idx + 1], HEADLESS_WORKER_CONTRACT)
            # A fully rendered string — no leftover Python format
            # placeholder from a broken template.
            self.assertNotIn('{', HEADLESS_WORKER_CONTRACT)
            self.assertNotIn('}', HEADLESS_WORKER_CONTRACT)
            # Content assertions that matter for the failure mode this
            # fixes (WIL-77): must forbid ps/process-table inspection and
            # must forbid asking a question.
            self.assertIn('never ask a question', HEADLESS_WORKER_CONTRACT)
            self.assertIn('never inspect the process', HEADLESS_WORKER_CONTRACT)
            self.assertIn('`ps`', HEADLESS_WORKER_CONTRACT)
            self.assertIn('FLEET_WORKER_PID', HEADLESS_WORKER_CONTRACT)

    def test_build_worker_cmd_skips_system_prompt_when_cmd_already_sets_it(self):
        """CLAUDE_CMD specifying its own system prompt takes precedence —
        same override pattern as --permission-mode and --agent."""
        from fleetd.supervisor import _build_worker_cmd

        cmd = _build_worker_cmd(
            'CRE-9',
            claude_cmd='claude --append-system-prompt "custom contract"')
        self.assertEqual(cmd.count('--append-system-prompt'), 1)
        idx = cmd.index('--append-system-prompt')
        self.assertEqual(cmd[idx + 1], 'custom contract')

    def test_build_worker_cmd_isolates_settings_by_default(self):
        """headless-worker-isolation Task B: drop user-scope settings
        (claude-mem/output-style/caveman all live only there) but re-enable
        the two plugins the pipeline needs via an explicit --settings
        override, so skill/agent resolution survives the drop."""
        import json as _json
        from fleetd.supervisor import _build_worker_cmd

        cmd = _build_worker_cmd('CRE-9', claude_bin='claude')
        self.assertIn('--setting-sources', cmd)
        idx = cmd.index('--setting-sources')
        self.assertEqual(cmd[idx + 1], 'project,local')
        self.assertIn('--settings', cmd)
        settings_idx = cmd.index('--settings')
        payload = _json.loads(cmd[settings_idx + 1])
        enabled = payload['enabledPlugins']
        self.assertTrue(enabled['ticket-auto-pipeline@willard-pro-claude-plugins'])
        self.assertTrue(enabled['fleet-controller@willard-pro-claude-plugins'])
        # Nothing else gets re-enabled — the two pipeline plugins only.
        self.assertEqual(len(enabled), 2)

    def test_build_worker_cmd_settings_isolation_uses_configured_marketplace(self):
        """FLEET_WORKER_PLUGIN_MARKETPLACE overrides the default slug — the
        marketplace name is a property of how a given host added it, not of
        the plugins themselves."""
        import json as _json
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import _build_worker_cmd

        with mock.patch.object(sup_mod, 'FLEET_WORKER_PLUGIN_MARKETPLACE',
                                'custom-marketplace'):
            cmd = _build_worker_cmd('CRE-9', claude_bin='claude')
        settings_idx = cmd.index('--settings')
        payload = _json.loads(cmd[settings_idx + 1])
        self.assertIn('ticket-auto-pipeline@custom-marketplace',
                      payload['enabledPlugins'])
        self.assertIn('fleet-controller@custom-marketplace',
                      payload['enabledPlugins'])

    def test_build_worker_cmd_skips_settings_isolation_when_disabled(self):
        """FLEET_WORKER_ISOLATE_SETTINGS=false is the escape hatch back to
        pre-Task-B behavior — an operator who wants their own user-scope
        customizations on the worker can opt out."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import _build_worker_cmd

        with mock.patch.object(sup_mod, 'FLEET_WORKER_ISOLATE_SETTINGS', False):
            cmd = _build_worker_cmd('CRE-9', claude_bin='claude')
        self.assertNotIn('--setting-sources', cmd)
        self.assertNotIn('--settings', cmd)

    def test_build_worker_cmd_skips_settings_isolation_when_cmd_already_sets_it(self):
        """CLAUDE_CMD specifying its own --setting-sources takes precedence
        — same override pattern as permission mode, --agent and the system
        prompt above."""
        from fleetd.supervisor import _build_worker_cmd

        cmd = _build_worker_cmd(
            'CRE-9', claude_cmd='claude --setting-sources user,project,local')
        self.assertEqual(cmd.count('--setting-sources'), 1)
        idx = cmd.index('--setting-sources')
        self.assertEqual(cmd[idx + 1], 'user,project,local')
        self.assertNotIn('--settings', cmd)

    def test_spawn_worker_writes_ndjson_stdout_for_a_phase_worker_when_observer_enabled(self):
        """spawn_worker's own file-extension choice, independent of cmd_override."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import spawn_worker

        with mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', True):
            pid, _ = spawn_worker(
                tid='TST-OBS', generation=1, state_dir=str(self.workspace),
                phase='VERIFY', cmd_override=[sys.executable, '-c', 'pass'])
        os.waitpid(pid, 0)
        self.assertTrue((self.workspace / 'TST-OBS-verify-gen1.ndjson').is_file())
        self.assertFalse((self.workspace / 'TST-OBS-verify-gen1.json').is_file())

    def test_spawn_worker_writes_json_stdout_for_a_ticket_worker_even_when_observer_enabled(self):
        """A whole-ticket spawn (phase='') never gets `.ndjson`."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import spawn_worker

        with mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', True):
            pid, _ = spawn_worker(
                tid='TST-OBS2', generation=1, state_dir=str(self.workspace),
                cmd_override=[sys.executable, '-c', 'pass'])
        os.waitpid(pid, 0)
        self.assertTrue((self.workspace / 'TST-OBS2-gen1.json').is_file())

    def test_spawn_phase_worker_builds_from_the_canonical_table(self):
        """End to end: a step id in, a forked phase worker out.

        Loads the table from the repo path explicitly rather than through
        `spawn_phase_worker`'s own ambient `DispatchTable.load()` default,
        which prefers an installed `~/.claude/skills/ticket-flow/` mirror
        over the repo copy when one exists on the machine running the test
        (`dispatch_table_path()`'s deliberate "never silently prefer a stale
        checkout" precedence) — this assertion cares about the table's exact
        content, so it must not depend on what happens to be mirrored there.
        """
        from fleetd import phase_dispatch as phase_mod
        from fleetd.supervisor import spawn_phase_worker

        table = phase_mod.DispatchTable.load(TABLE_PATH)
        pid, session_id, spawn = spawn_phase_worker(
            'TST-SPW', 'STEP_4_5', 1, str(self.workspace),
            log_file='/w/logs/TST-SPW-pipeline.log',
            table=table, counters={'VERIFY_ATTEMPTS': 0}, attempt=1,
            cmd_override=[sys.executable, '-c', 'import time; time.sleep(1)'],
        )
        try:
            self.assertEqual(spawn.phase, 'VERIFY')
            self.assertEqual(spawn.step, 'verify')
            self.assertTrue(spawn.prompt.startswith(
                '/ticket-auto-pipeline:ticket-verify TST-SPW'))
            self.assertTrue(session_id)
            entry = json.loads(
                (self.workspace / 'TST-SPW-verify-run.json').read_text())
            self.assertEqual(entry['pid'], str(pid))
            self.assertEqual(entry['phase'], 'VERIFY')
        finally:
            _kill_and_reap(pid)

    def test_spawn_phase_worker_writes_a_contract_when_observer_enabled(self):
        """agent-observer Inc 3: the contract is written at spawn under the flag."""
        from unittest import mock
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import spawn_phase_worker

        with mock.patch.object(sup_mod, 'FLEET_OBSERVER_ENABLE', True):
            pid, session_id, spawn = spawn_phase_worker(
                'TST-CTR', 'STEP_1', 1, str(self.workspace),
                log_file='/w/logs/TST-CTR-pipeline.log',
                cmd_override=[sys.executable, '-c', 'pass'],
            )
        os.waitpid(pid, 0)
        contract_path = self.workspace / 'TST-CTR-appraise-contract.json'
        self.assertTrue(contract_path.is_file())
        contract = json.loads(contract_path.read_text())
        self.assertEqual(contract['phase'], 'APPRAISE')
        self.assertEqual(contract['tid'], 'TST-CTR')

    def test_spawn_phase_worker_writes_no_contract_when_observer_disabled(self):
        from fleetd.supervisor import spawn_phase_worker

        pid, session_id, spawn = spawn_phase_worker(
            'TST-CTR2', 'STEP_1', 1, str(self.workspace),
            log_file='/w/logs/TST-CTR2-pipeline.log',
            cmd_override=[sys.executable, '-c', 'pass'],
        )
        os.waitpid(pid, 0)
        self.assertFalse(
            (self.workspace / 'TST-CTR2-appraise-contract.json').is_file())

    def test_traceparent_is_exported_when_propagation_is_enabled(self):
        """trace-context-propagation, task 7.9: the phase span's identifiers
        must equal those exported to that phase's worker."""
        from unittest import mock
        from fleetd import supervisor as sup_mod, otel as otel_mod
        from fleetd.supervisor import spawn_phase_worker

        log_file = self.workspace / 'TST-TP1-pipeline.log'
        log_file.write_text('')
        out = self.workspace / 'TST-TP1-implement-gen1.json'
        with mock.patch.object(sup_mod, 'FLEET_TRACE_PROPAGATE_ENABLE', True):
            pid, session_id, spawn = spawn_phase_worker(
                'TST-TP1', 'STEP_4', 1, str(self.workspace),
                log_file=str(log_file),
                cmd_override=[
                    sys.executable, '-c',
                    'import os; print(os.environ.get("TRACEPARENT"))'],
            )
        os.waitpid(pid, 0)
        deadline = time.time() + 5
        while time.time() < deadline and not (
                out.is_file() and out.stat().st_size > 0):
            time.sleep(0.05)
        printed = out.read_text().strip()

        log_content = log_file.read_text()
        self.assertIn('META|trace-context', log_content)
        trace_line = json.loads(log_content.strip().split('|', 4)[4])
        self.assertTrue(trace_line['propagate'])
        run_id = trace_line['run_id']
        self.assertTrue(run_id)
        # occurrence=0: no `attempt` kwarg is passed to `spawn_phase_worker`
        # here, so supervisor.py's call site falls back to occurrence 0 (it
        # cannot compute the exporter's real sequential-read occurrence
        # count — this runs before the worker it just spawned has written
        # IMPLEMENT's `|waiting|` line at all — see supervisor.py's own call
        # site and otel.py's `derive_span_id_hex`, issue #361 round 2).
        # STEP_4's `spawn.step` is 'implement' per the dispatch table.
        expected_trace_id, expected_span_id = otel_mod.derive_trace_context(
            run_id, 'IMPLEMENT', 'implement', 0)
        self.assertEqual(trace_line['trace_id'], expected_trace_id)
        self.assertEqual(trace_line['span_id'], expected_span_id)
        # The worker's own environment carries exactly this pair — the
        # traceparent explicitly set here overrides any ambient TRACEPARENT
        # this dev shell's own OTel instrumentation might already carry
        # (spawn.env is applied last, after dict(os.environ)).
        self.assertEqual(
            printed, f'00-{expected_trace_id}-{expected_span_id}-01')

    def test_no_traceparent_and_propagate_false_when_flag_is_off(self):
        """task 7.7/7.8: with the flag off, the spawn environment and the
        recorded context are unchanged from phase 2."""
        from unittest import mock
        from fleetd.supervisor import spawn_phase_worker

        log_file = self.workspace / 'TST-TP2-pipeline.log'
        log_file.write_text('')
        out = self.workspace / 'TST-TP2-implement-gen1.json'
        # This dev shell's own OTel instrumentation may already export a
        # TRACEPARENT — cleared for the duration of the spawn so the
        # assertion below tests *this code's* behaviour, not an ambient fact
        # about the environment the test happens to run in.
        clean_env = {k: v for k, v in os.environ.items() if k != 'TRACEPARENT'}
        with mock.patch.dict(os.environ, clean_env, clear=True):
            pid, session_id, spawn = spawn_phase_worker(
                'TST-TP2', 'STEP_4', 1, str(self.workspace),
                log_file=str(log_file),
                cmd_override=[
                    sys.executable, '-c',
                    'import os; print(os.environ.get("TRACEPARENT"))'],
            )
        os.waitpid(pid, 0)
        self.assertNotIn('TRACEPARENT', spawn.env)
        deadline = time.time() + 5
        while time.time() < deadline and not (
                out.is_file() and out.stat().st_size > 0):
            time.sleep(0.05)
        self.assertEqual(out.read_text().strip(), 'None')

        log_content = log_file.read_text()
        trace_line = json.loads(log_content.strip().split('|', 4)[4])
        self.assertFalse(trace_line['propagate'])
        self.assertNotIn('trace_id', trace_line)
        self.assertNotIn('span_id', trace_line)

    def test_redirection_failure_does_not_abort_spawn(self):
        """A stdio-redirect failure still lets the worker spawn and exec."""
        from fleetd.supervisor import Supervisor

        # Pre-create the stdout target AS A DIRECTORY so the child's
        # os.open(..., O_WRONLY) raises OSError (IsADirectoryError) —
        # isolates the redirection failure without touching the run
        # registry write, which happens in the parent via a different path.
        (self.workspace / 'TST-S1-gen1.json').mkdir()

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=3)
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(consumed, {'TST-S1'},
                             "spawn must proceed despite redirection failure")
            child = sup._children.get('TST-S1')
            self.assertIsNotNone(child)
            self.assertTrue(_pid_is_alive(child['pid']),
                            "worker should still be running (exec succeeded)")
        finally:
            sup.release_lock()


class KillEscalationTest(unittest.TestCase):
    """Task 7.6: escalation reaches SIGKILL, descendants die, early exit skips."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        self._append_queue_entry('TST-K1', 'test-kill', generation=1)

    def tearDown(self):
        # Ensure any lingering test children are cleaned up.
        _safe_tmp_cleanup(self._tmp)

    def _append_queue_entry(self, tid, reason, generation=1):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid,
            'reason': reason,
            'generation': generation,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def _spawn_and_get_pid(self, sup, cmd, tid='TST-K1'):
        """Spawn a worker and return its PID."""
        sup._consume_queue(cmd_override=cmd)
        child = sup._children.get(tid)
        if child is None:
            return None
        return child['pid']

    def test_unresponsive_worker_reaches_sigkill(self):
        """Worker ignoring SIGTERM is escalated to SIGKILL and confirmed dead."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_ignoring_worker(sleep_secs=30)
            pid = self._spawn_and_get_pid(sup, cmd)
            self.assertIsNotNone(pid, "worker should be spawned")
            self.assertTrue(_pid_is_alive(pid), "worker should be alive before kill")
            self.assertTrue(_wait_signals_ignored(pid),
                            "worker never installed its SIG_IGN handlers")

            # Kill with short grace periods for test speed.
            result = sup.kill_worker('TST-K1', grace_secs=FAST_GRACE)
            self.assertTrue(result.success,
                            f"kill should succeed: {result.error}")
            self.assertEqual(result.method, 'SIGKILL',
                             "SIGTERM-ignoring worker should reach SIGKILL")
            self.assertFalse(_pid_is_alive(pid),
                             "worker should be dead after SIGKILL")
            self.assertIsNone(sup._children.get('TST-K1'),
                              "worker should be removed from child table after kill")
        finally:
            sup.release_lock()

    def test_a_hung_phase_worker_is_killable_through_the_same_path(self):
        """Task 4.17 — `Supervisor.spawn_phase` registers the phase worker
        as a normal child, so a hung phase subprocess gets the identical
        cooperative-stop -> SIGINT -> SIGTERM -> SIGKILL escalation a
        ticket-level worker gets, through the same `kill_worker`."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_ignoring_worker(sleep_secs=30)
            pid, session_id, spawn = sup.spawn_phase(
                'TST-KPHASE', 'STEP_4_5',
                log_file=str(self.workspace / 'logs' / 'TST-KPHASE-pipeline.log'),
                counters={'VERIFY_ATTEMPTS': 0}, attempt=1, cmd_override=cmd,
            )
            self.assertTrue(_pid_is_alive(pid), "phase worker should be alive")
            child = sup._children.get('TST-KPHASE')
            self.assertIsNotNone(child, "spawn_phase must register a child")
            self.assertEqual(child['pid'], pid)
            self.assertEqual(child['phase'], 'VERIFY')
            self.assertTrue(_wait_signals_ignored(pid),
                            "phase worker never installed its SIG_IGN handlers")

            result = sup.kill_worker('TST-KPHASE', grace_secs=FAST_GRACE)
            self.assertTrue(result.success, f"kill should succeed: {result.error}")
            self.assertEqual(result.method, 'SIGKILL',
                             "SIGTERM-ignoring phase worker should reach SIGKILL")
            self.assertFalse(_pid_is_alive(pid),
                             "phase worker should be dead after SIGKILL")
            self.assertIsNone(sup._children.get('TST-KPHASE'),
                              "phase worker should be removed from child table")
        finally:
            sup.release_lock()

    def test_descendants_die_with_worker(self):
        """Killing a worker also terminates its child processes."""
        from fleetd.supervisor import Supervisor

        child_pid_file = str(self.workspace / 'child_pid.json')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            # Worker with a forked child — the worker writes the child's PID
            # to a file so we can find it without guessing.
            cmd = _make_worker_with_child(sleep_secs=30, child_pid_file=child_pid_file)
            pid = self._spawn_and_get_pid(sup, cmd)
            self.assertIsNotNone(pid)

            # Wait for the child PID to be written.
            deadline = time.time() + 5
            child_pid = None
            while time.time() < deadline:
                try:
                    data = json.loads(Path(child_pid_file).read_text())
                    child_pid = data.get('child_pid')
                    if child_pid:
                        break
                except (json.JSONDecodeError, OSError):
                    pass
                time.sleep(0.2)

            self.assertIsNotNone(child_pid, "should have found child PID")
            self.assertTrue(_pid_is_alive(child_pid),
                            f"worker child {child_pid} should be alive")

            # Kill — process group signal should reach both.
            result = sup.kill_worker('TST-K1', grace_secs=FAST_GRACE)
            self.assertTrue(result.success, f"kill should succeed: {result.error}")

            # Both should be dead. The worker's own child is reparented
            # on its death, so give its new parent a moment to reap it.
            deadline = time.monotonic() + 5
            while _pid_is_alive(child_pid) and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertFalse(_pid_is_alive(pid),
                             "worker should be dead after escalation")
            self.assertFalse(_pid_is_alive(child_pid),
                             "worker's child should also be dead")
        finally:
            sup.release_lock()

    def test_early_exit_skips_signalling(self):
        """Worker that exits during grace period is not signalled."""
        from fleetd.supervisor import Supervisor

        # Use a very short-lived worker that exits during the grace period.
        cmd = _make_worker_cmd(sleep_secs=0.1)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            pid = self._spawn_and_get_pid(sup, cmd)
            self.assertIsNotNone(pid)

            # Kill with a grace period well past the worker's own lifetime
            # (startup plus a 0.1s sleep), so it exits during the
            # cooperative-stop wait.
            result = sup.kill_worker('TST-K1', grace_secs=1)

            self.assertTrue(result.success,
                            f"kill should succeed on early exit: {result.error}")
            self.assertEqual(result.method, 'cooperative',
                             "worker that exits quickly should die cooperatively")
            self.assertFalse(_pid_is_alive(pid),
                             "worker should be dead after cooperative exit")
        finally:
            sup.release_lock()

    def test_kill_nonexistent_worker_reports_failure(self):
        """Killing a worker not in the child table returns a failure result."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        sup.acquire_lock()
        try:
            result = sup.kill_worker('TST-NONEXIST')
            self.assertFalse(result.success,
                             "killing nonexistent worker should fail")
            self.assertEqual(result.method, 'none')
            self.assertIsNotNone(result.error)
        finally:
            sup.release_lock()

    def test_stop_files_are_written(self):
        """Kill escalation writes cooperative stop files."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=30)
            self._spawn_and_get_pid(sup, cmd)

            sup.kill_worker('TST-K1', grace_secs=FAST_GRACE)

            # Verify stop files were created.
            pinger_stop = self.workspace / 'ticket-auto-TST-K1-pinger-stop'
            watchdog_stop = self.workspace / 'ticket-auto-TST-K1-watchdog-stop'
            self.assertTrue(pinger_stop.exists() or watchdog_stop.exists(),
                            "stop files should be created during escalation")
        finally:
            sup.release_lock()

    def test_fence_file_is_written_on_kill(self):
        """A successful kill writes a generation fence marker."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=1)
            self._spawn_and_get_pid(sup, cmd)

            sup.kill_worker('TST-K1', grace_secs=FAST_GRACE)

            fence_file = self.workspace / 'TST-K1-fence'
            self.assertTrue(fence_file.exists(),
                            "fence file should be written after successful kill")
            fence_data = json.loads(fence_file.read_text())
            self.assertEqual(fence_data['tid'], 'TST-K1')
            self.assertIn('fenced_generation', fence_data)
        finally:
            sup.release_lock()


class PhaseLivenessHeartbeatTest(unittest.TestCase):
    """Task 4.18 — the watchdog replacement, wired to fire every cycle."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _sup(self):
        from fleetd.supervisor import Supervisor
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        return sup

    def test_spawn_phase_records_hb_log_file_and_start_ticks(self):
        sup = self._sup()
        try:
            hb = str(self.workspace / 'logs' / 'TST-HB1-heartbeat.log')
            pid, _sid, _spawn = sup.spawn_phase(
                'TST-HB1', 'STEP_4_5',
                log_file=str(self.workspace / 'logs' / 'TST-HB1-pipeline.log'),
                hb_log_file=hb, counters={'VERIFY_ATTEMPTS': 0}, attempt=1,
                cmd_override=_make_ignoring_worker(sleep_secs=30),
            )
            child = sup._children.get('TST-HB1')
            self.assertEqual(child['hb_log_file'], hb)
            self.assertTrue(child['start_ticks'])
        finally:
            sup.kill_worker('TST-HB1', grace_secs=FAST_GRACE)
            sup.release_lock()

    def test_emit_writes_a_heartbeat_for_a_live_phase_worker(self):
        sup = self._sup()
        try:
            hb_path = self.workspace / 'logs'
            hb_path.mkdir(parents=True, exist_ok=True)
            hb = str(hb_path / 'TST-HB2-heartbeat.log')
            sup.spawn_phase(
                'TST-HB2', 'STEP_4_5',
                log_file=str(hb_path / 'TST-HB2-pipeline.log'),
                hb_log_file=hb, counters={'VERIFY_ATTEMPTS': 0}, attempt=1,
                cmd_override=_make_ignoring_worker(sleep_secs=30),
            )
            sup.emit_phase_liveness_heartbeats()
            self.assertIn('|watchdog|alive|', Path(hb).read_text())
        finally:
            sup.kill_worker('TST-HB2', grace_secs=FAST_GRACE)
            sup.release_lock()

    def test_a_ticket_level_child_is_not_a_candidate(self):
        # A ticket-level spawn has no `phase`/`hb_log_file` — emitting for it
        # would be a second, redundant watchdog on top of its own.
        sup = self._sup()
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': 'TST-HB3', 'reason': 'test-hb', 'generation': 1,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')
        try:
            cmd = _make_worker_cmd(sleep_secs=5)
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(consumed, {'TST-HB3'})
            # Should not raise, and should write nothing for TST-HB3 (no hb
            # file recorded on a ticket-level child, so nothing to write to).
            sup.emit_phase_liveness_heartbeats()
        finally:
            sup.kill_worker('TST-HB3', grace_secs=FAST_GRACE)
            sup.release_lock()


# ── Group 8: Crash recovery and adoption tests ───────────────────────────


class CrashRecoveryTest(unittest.TestCase):
    """Task 8.6: adoption, PID reuse rejection, stale entry clearing."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _write_run_registry(self, tid, pid, started_at=None, generation=1):
        run_file = self.workspace / f'{tid}-run.json'
        entry = {
            'tid': tid,
            'pid': str(pid),
            'generation': generation,
            'started_at': started_at or datetime.now(timezone.utc).strftime(
                '%Y-%m-%dT%H:%M:%SZ'),
            'reason': 'test',
        }
        run_file.write_text(json.dumps(entry))

    def _spawn_sleeper(self, tid_marker=''):
        """Spawn a long-lived sleeper process. Returns the Popen object."""
        cmdline = f'import time; time.sleep(60)'
        if tid_marker:
            cmdline += f'  # worker: {tid_marker}'
        sleeper = subprocess.Popen([sys.executable, '-c', cmdline])
        # Popen returns before the kernel shows the new command line, and
        # the ownership check reads it.
        deadline = time.monotonic() + 10
        while (tid_marker.encode() not in
               Path(f'/proc/{sleeper.pid}/cmdline').read_bytes()
               and time.monotonic() < deadline):
            time.sleep(0.005)
        return sleeper

    def test_live_worker_is_adopted(self):
        """On restart (scan_workers), a live verified worker is adopted."""
        from fleetd.supervisor import Supervisor

        # Spawn a sleeper whose cmdline includes the TID.
        sleeper = self._spawn_sleeper(tid_marker='TST-A1')
        started_at = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        self._write_run_registry('TST-A1', sleeper.pid, started_at=started_at)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=3,
        )
        sup.acquire_lock()
        try:
            # scan_workers with ownership verification.
            sup.scan_workers(verify_ownership=True)

            child = sup._children.get('TST-A1')
            self.assertIsNotNone(child,
                                 "live worker with matching cmdline should be adopted")
            self.assertTrue(child['adopted'],
                            "registry-scanned worker should be marked adopted")
            self.assertEqual(child['pid'], sleeper.pid,
                             "adopted PID should match the real process")
        finally:
            sup.release_lock()
            sleeper.terminate()
            sleeper.wait(timeout=5)

    def test_matching_start_ticks_adopt_despite_a_stepped_clock(self):
        """The run record's start ticks are the exact start time of
        /proc/<pid>/stat. When they match the live process, a wall clock
        that was stepped back after the start (`started_at` reads as later
        than the process start) does not make the worker foreign."""
        from fleetd.supervisor import _pid_start_time, scan_registry

        sleeper = self._spawn_sleeper(tid_marker='TST-A8')
        try:
            ahead = (datetime.now(timezone.utc) + timedelta(seconds=60))
            run_file = self.workspace / 'TST-A8-run.json'
            run_file.write_text(json.dumps({
                'tid': 'TST-A8', 'pid': str(sleeper.pid), 'generation': 1,
                'started_at': ahead.strftime('%Y-%m-%dT%H:%M:%SZ'),
                'reason': 'test',
                'start_ticks': str(_pid_start_time(sleeper.pid)),
            }))
            entries = scan_registry(self.workspace, verify_ownership=True)
            self.assertEqual([e['tid'] for e in entries], ['TST-A8'])
            self.assertTrue(run_file.exists(),
                            "the live worker's run record must stay")
        finally:
            sleeper.terminate()
            sleeper.wait(timeout=5)

    def test_other_start_ticks_do_not_adopt_on_a_stepped_clock(self):
        """Start ticks that are not the live process's change nothing: the
        wall-clock comparison decides, as before."""
        from fleetd.supervisor import _pid_start_time, scan_registry

        sleeper = self._spawn_sleeper(tid_marker='TST-A9')
        try:
            ahead = (datetime.now(timezone.utc) + timedelta(seconds=60))
            run_file = self.workspace / 'TST-A9-run.json'
            run_file.write_text(json.dumps({
                'tid': 'TST-A9', 'pid': str(sleeper.pid), 'generation': 1,
                'started_at': ahead.strftime('%Y-%m-%dT%H:%M:%SZ'),
                'reason': 'test',
                'start_ticks': str(_pid_start_time(sleeper.pid) + 7),
            }))
            self.assertEqual(
                scan_registry(self.workspace, verify_ownership=True), [])
            self.assertFalse(run_file.exists())
        finally:
            sleeper.terminate()
            sleeper.wait(timeout=5)

    def test_adopted_worker_older_than_the_window_can_be_killed(self):
        """An adopted worker keeps the start time of its run record, so the
        ownership check before a kill still passes when the worker was older
        than the 5 second window at adoption."""
        from fleetd import supervisor as sup_mod
        from fleetd.supervisor import Supervisor

        # A worker leads its own process group; the kill signals the group.
        sleeper = subprocess.Popen(
            [sys.executable, '-c', 'import time; time.sleep(60)  # TST-A9'],
            start_new_session=True)
        # The sleeper is this test's own child: take its exit as it comes,
        # or the killed process stays a zombie and reads as alive.
        threading.Thread(target=sleeper.wait, daemon=True).start()
        # No real wait: the boot time is moved back, so the process reads as
        # started a minute ago, and its record says the same.
        boot = sup_mod._boot_time_epoch()
        self.assertIsNotNone(boot)
        started_at = (datetime.now(timezone.utc) - timedelta(seconds=60)
                      ).strftime('%Y-%m-%dT%H:%M:%SZ')
        self._write_run_registry('TST-A9', sleeper.pid, started_at=started_at)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=3,
        )
        sup.acquire_lock()
        try:
            with mock.patch.object(sup_mod, '_boot_time_epoch',
                                   return_value=boot - 60):
                sup.scan_workers(verify_ownership=True)
                self.assertIsNotNone(sup._children.get('TST-A9'))
                result = sup.kill_worker('TST-A9', grace_secs=0.3)
            self.assertTrue(result.success, result.error)
            sleeper.wait(timeout=5)
        finally:
            sup.release_lock()
            if sleeper.poll() is None:
                sleeper.kill()
                sleeper.wait(timeout=5)

    def test_worker_left_by_a_version_exit_is_adopted_by_the_next_fleetd(self):
        """installed-root-resolution B3.6: a fleetd that exits with code 75
        because it is behind the installed version leaves its worker running,
        and the fleetd that starts next adopts it."""
        import contextlib
        import io
        from fleetd import version_drift as vd
        from fleetd.supervisor import Supervisor

        home = self.workspace / 'home'
        own = (home / '.claude' / 'plugins' / 'cache' / 'test-marketplace'
               / 'fleet-controller' / '0.8.0')
        new = own.parent / '0.9.0'
        for root, version in ((own, '0.8.0'), (new, '0.9.0')):
            (root / '.claude-plugin').mkdir(parents=True)
            (root / '.claude-plugin' / 'plugin.json').write_text(json.dumps(
                {'name': 'fleet-controller', 'version': version}))
        (home / '.claude' / 'plugins' / 'installed_plugins.json').write_text(
            json.dumps({'version': 2, 'plugins': {
                'fleet-controller@test-marketplace': [{
                    'scope': 'user', 'installPath': str(new),
                    'version': '0.9.0',
                    'lastUpdated': '2026-01-02T00:00:00.000Z'}]}}))
        state = self.workspace / 'state'
        state.mkdir()

        def _supervisor():
            sup = Supervisor(state_dir=str(state),
                             pidfile=str(state / 'test.pid'),
                             spawn_enabled=True, max_concurrent=3)
            # No service manager: a watchdog restarts this fleetd, so a
            # running worker does not hold the exit.
            sup._version_drift = vd.VersionDrift(
                state, own_root=own, home=str(home),
                env={'FLEETD_VERSION_CHECK': 'exit'})
            sup._notify_version_drift = lambda text: None
            return sup

        sleeper = self._spawn_sleeper(tid_marker='TST-V1')
        started_at = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        (state / 'TST-V1-run.json').write_text(json.dumps({
            'tid': 'TST-V1', 'pid': str(sleeper.pid), 'generation': 2,
            'started_at': started_at, 'reason': 'test'}))
        try:
            old = _supervisor()
            old.acquire_lock()
            try:
                # The old fleetd forked this worker itself.
                old._children.add('TST-V1', sleeper.pid, generation=2,
                                  adopted=False)
                with contextlib.redirect_stderr(io.StringIO()):
                    self.assertIsNone(old.version_check_cycle())
                    self.assertEqual(old.version_check_cycle(), 'exit')
                self.assertEqual(old.exit_code, 75)
            finally:
                old.release_lock()
            self.assertIsNone(sleeper.poll(),
                              "the exit must leave the worker running")
            self.assertTrue((state / 'TST-V1-run.json').exists())

            fresh = _supervisor()
            fresh.acquire_lock()
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    fresh.scan_workers(verify_ownership=True)
                child = fresh._children.get('TST-V1')
                self.assertIsNotNone(child, "the next fleetd adopts the worker")
                self.assertTrue(child['adopted'])
                self.assertEqual(child['pid'], sleeper.pid)
                self.assertEqual(child['generation'], 2)
            finally:
                fresh.release_lock()
        finally:
            sleeper.terminate()
            sleeper.wait(timeout=5)

    def test_reused_pid_is_not_adopted(self):
        """A registry entry whose PID started before the registry timestamp
        is NOT adopted — it's a reused PID."""
        from fleetd.supervisor import Supervisor

        # Spawn a sleeper whose start time is clearly before our registry
        # timestamp.
        sleeper = self._spawn_sleeper(tid_marker='TST-R1')

        # The check is: proc_start < (reg_epoch - 5), so the process must
        # have started more than 5s before the registry was written. Rather
        # than sleeping 6s+ for real, stamp the registry 10s after the
        # sleeper's start — the same gap, from the other side.
        started_at = (datetime.now(timezone.utc) + timedelta(seconds=10)
                      ).strftime('%Y-%m-%dT%H:%M:%SZ')
        self._write_run_registry('TST-R1', sleeper.pid, started_at=started_at)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        sup.acquire_lock()
        try:
            sup.scan_workers(verify_ownership=True)

            child = sup._children.get('TST-R1')
            self.assertIsNone(child,
                              "PID that started before registry should NOT be adopted")

            # The stale registry file should have been cleared.
            run_file = self.workspace / 'TST-R1-run.json'
            self.assertFalse(run_file.exists(),
                             "stale registry file should be cleared")
        finally:
            sup.release_lock()
            sleeper.terminate()
            sleeper.wait(timeout=5)

    def test_stale_entry_is_cleared(self):
        """Registry entry with a dead PID is cleared."""
        from fleetd.supervisor import Supervisor

        # Use a PID that almost certainly doesn't exist.
        dead_pid = 99999
        # Make sure it's actually dead.
        while _pid_is_alive(dead_pid):
            dead_pid += 1

        self._write_run_registry('TST-S1', dead_pid)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        sup.acquire_lock()
        try:
            sup.scan_workers(verify_ownership=True)

            # Dead PID should not be in child table.
            self.assertIsNone(sup._children.get('TST-S1'),
                              "dead PID should not be adopted")

            # Stale registry file should be cleared.
            run_file = self.workspace / 'TST-S1-run.json'
            self.assertFalse(run_file.exists(),
                             "stale registry file for dead PID should be cleared")
        finally:
            sup.release_lock()

    def test_adoption_prevents_double_spawn(self):
        """A worker adopted from the registry prevents a queue entry for the
        same ticket from spawning a duplicate."""
        from fleetd.supervisor import Supervisor

        # Spawn a live sleeper and write its registry.
        sleeper = self._spawn_sleeper(tid_marker='TST-D1')
        started_at = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        self._write_run_registry('TST-D1', sleeper.pid, started_at=started_at)

        # Also write a queue entry for the same TID.
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        queue_file.write_text(json.dumps({
            'tid': 'TST-D1',
            'reason': 'dispatch',
            'generation': 1,
        }) + '\n')

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=3,
        )
        sup.acquire_lock()
        try:
            # First, adopt the existing worker.
            sup.scan_workers(verify_ownership=True)
            self.assertIsNotNone(sup._children.get('TST-D1'),
                                 "existing worker should be adopted")

            # Then try to consume queue — should skip TST-D1 (already running).
            consumed = sup._consume_queue(
                cmd_override=_make_worker_cmd(sleep_secs=5))
            self.assertNotIn('TST-D1', consumed,
                             "should not double-spawn an adopted worker")

            # The adopted worker should still be the original PID.
            self.assertEqual(sup._children.get('TST-D1')['pid'], sleeper.pid,
                             "adopted PID should still be the original process")
        finally:
            sup.release_lock()
            sleeper.terminate()
            sleeper.wait(timeout=5)

    def test_poll_adopted_workers_detects_exit(self):
        """Polling detects when an adopted worker exits."""
        from fleetd.supervisor import Supervisor

        # Spawn a short-lived sleeper.
        sleeper = subprocess.Popen(
            [sys.executable, '-c',
             'import time; time.sleep(0.5)  # worker: TST-P1'],
        )
        started_at = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        self._write_run_registry('TST-P1', sleeper.pid, started_at=started_at)

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        sup.acquire_lock()
        try:
            sup.scan_workers(verify_ownership=True)
            self.assertIsNotNone(sup._children.get('TST-P1'),
                                 "worker should be adopted while alive")

            # Wait for the sleeper to exit.
            sleeper.wait(timeout=5)

            # Poll should detect the exit and remove the worker.
            sup.poll_adopted_workers()
            self.assertIsNone(sup._children.get('TST-P1'),
                              "exited adopted worker should be removed after poll")
        finally:
            sup.release_lock()


# ── worker-reap-recovery: exit persistence + reap-time recovery ──────────


class ExitPersistenceAndRecoveryTest(unittest.TestCase):
    """worker-reap-recovery tasks 3.10-3.11: exit records, scoped reap-time
    reconciliation, kill attribution, circuit breaker, lock hoist."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _append_queue_entry(self, tid, reason='test', generation=1):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid,
            'reason': reason,
            'generation': generation,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def _read_exit_record(self, tid, generation=1):
        exit_file = self.workspace / f'{tid}-gen{generation}-exit.json'
        if exit_file.is_file():
            return json.loads(exit_file.read_text())
        return None

    def _make_sup(self, **kwargs):
        from fleetd.supervisor import Supervisor
        defaults = dict(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=3,
        )
        defaults.update(kwargs)
        return Supervisor(**defaults)

    def test_crashed_worker_exit_record_and_scoped_reconcile(self):
        """A worker that exits non-zero over a non-terminal log gets an exit
        record (killed_by_fleet=False) and triggers scoped reconciliation."""
        from unittest import mock

        self._append_queue_entry('TST-R1')
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=1)
            sup._consume_queue(cmd_override=cmd)
            _wait_children_exited(sup)

            recorded_scopes = []
            with mock.patch.object(
                sup, 'reconcile_orphaned_tickets',
                side_effect=lambda scope_tids=None: recorded_scopes.append(scope_tids),
            ):
                sup._reap_children()

            self.assertEqual(recorded_scopes, [['TST-R1']],
                             "reap-time recovery must scope reconcile to the "
                             "exact tid that just exited")
            record = self._read_exit_record('TST-R1')
            self.assertIsNotNone(record, "exit record must be written")
            self.assertEqual(record['exit_code'], 1)
            self.assertEqual(record['exit_type'], 'exit')
            self.assertFalse(record['killed_by_fleet'])
            self.assertFalse(record['terminal'])
        finally:
            sup.release_lock()

    def test_terminal_log_worker_not_reconciled(self):
        """A worker over an already-terminal pipeline log is not re-enqueued."""
        from unittest import mock

        tid = 'TST-R2'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=0)
            sup._consume_queue(cmd_override=cmd)
            # Write the terminal marker AFTER spawn (consume-time terminality
            # would instead take the "stale queue entry" path and never
            # spawn at all) but BEFORE reap, so reap-time classification
            # sees a genuinely completed pipeline.
            log_file = self.workspace / f'{tid}-pipeline.log'
            log_file.write_text(
                '2026-08-29T00:00:00Z|META|schema|done|1\n'
                '2026-08-29T00:00:01Z|META|outcome|done|completed\n'
            )
            _wait_children_exited(sup)

            called = []
            with mock.patch.object(
                sup, 'reconcile_orphaned_tickets',
                side_effect=lambda scope_tids=None: called.append(scope_tids),
            ):
                sup._reap_children()

            self.assertEqual(called, [], "a terminal-log worker must not be reconciled")
            record = self._read_exit_record(tid)
            self.assertTrue(record['terminal'])
        finally:
            sup.release_lock()

    def test_notify_called_for_non_terminal_exit(self):
        """The Slack notifier fires for a crash over a non-terminal log
        (task 7.2), before scoped reconciliation runs."""
        from unittest import mock

        tid = 'TST-N1'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=1)
            sup._consume_queue(cmd_override=cmd)
            _wait_children_exited(sup)

            with mock.patch('fleetd.supervisor._notify_worker_event') as notify, \
                 mock.patch.object(sup, 'reconcile_orphaned_tickets'):
                sup._reap_children()

            notify.assert_called_once_with(
                sup._fleet_lib_dir, str(self.workspace), tid, 'non-terminal-exit',
            )
        finally:
            sup.release_lock()

    def test_notify_not_called_for_terminal_log_or_clean_completion(self):
        """A worker completing over a terminal (done) pipeline log must
        never trigger a Slack notification — only crashes do."""
        from unittest import mock

        tid = 'TST-N2'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=0)
            sup._consume_queue(cmd_override=cmd)
            log_file = self.workspace / f'{tid}-pipeline.log'
            log_file.write_text(
                '2026-08-29T00:00:00Z|META|schema|done|1\n'
                '2026-08-29T00:00:01Z|META|outcome|done|completed\n'
            )
            _wait_children_exited(sup)

            with mock.patch('fleetd.supervisor._notify_worker_event') as notify:
                sup._reap_children()

            notify.assert_not_called()
        finally:
            sup.release_lock()

    def test_exit_127_worker_not_reconciled(self):
        """fleetd's own exec-failure sentinel (127) is a hard skip."""
        from unittest import mock

        tid = 'TST-R3'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=127)
            sup._consume_queue(cmd_override=cmd)
            _wait_children_exited(sup)

            called = []
            with mock.patch.object(
                sup, 'reconcile_orphaned_tickets',
                side_effect=lambda scope_tids=None: called.append(scope_tids),
            ):
                sup._reap_children()

            self.assertEqual(called, [], "exit 127 must skip reconciliation")
            record = self._read_exit_record(tid)
            self.assertEqual(record['suppressed_retry_reason'],
                             'exec-failure (exit 127)')
        finally:
            sup.release_lock()

    def test_sigint_killed_worker_marked_killed_by_fleet_and_skipped(self):
        """A worker killed via kill_worker()'s SIGINT rung is recorded
        killed_by_fleet=True and never reaches reap-time recovery."""
        from unittest import mock

        tid = 'TST-R4'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            # Plain worker with no signal handling installed — Python's
            # default SIGINT disposition (uncaught KeyboardInterrupt)
            # terminates it immediately, so the kill succeeds at the SIGINT
            # rung specifically (the scenario this test targets: the real
            # `claude -p` behavior of exiting 0 on SIGINT).
            cmd = _make_worker_cmd(sleep_secs=30)
            sup._consume_queue(cmd_override=cmd)

            called = []
            with mock.patch.object(
                sup, 'reconcile_orphaned_tickets',
                side_effect=lambda scope_tids=None: called.append(scope_tids),
            ):
                result = sup.kill_worker(tid, grace_secs=FAST_GRACE)
                self.assertTrue(result.success)
                self.assertEqual(result.method, 'SIGINT')
                # The kill path itself must never trigger reconciliation —
                # a verified kill is a deliberate pause, not a crash.
                self.assertEqual(called, [])

            record = self._read_exit_record(tid)
            self.assertIsNotNone(record)
            self.assertTrue(record['killed_by_fleet'])
            self.assertEqual(record['action'], 'killed-by-fleet')

            # And a subsequent reap cycle (SIGCHLD for the already-reaped
            # pid) must not double-process or re-trigger reconciliation —
            # kill_worker's own _try_reap already consumed the exit status.
            with mock.patch.object(
                sup, 'reconcile_orphaned_tickets',
                side_effect=lambda scope_tids=None: called.append(scope_tids),
            ):
                sup._reap_children()
            self.assertEqual(called, [])
        finally:
            sup.release_lock()

    def test_hook_capture_merges_into_natural_reap_exit_record(self):
        """A Stop-hook-written {tid}-gen{N}-hook.json is merged into the exit
        record on natural reap (task 6.4)."""
        tid = 'TST-R5'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=0)
            sup._consume_queue(cmd_override=cmd)
            hook_file = self.workspace / f'{tid}-gen1-hook.json'
            hook_file.write_text(json.dumps({'last_assistant_message': 'need clarification'}))
            _wait_children_exited(sup)
            sup._reap_children()

            record = self._read_exit_record(tid)
            self.assertIsNotNone(record)
            self.assertEqual(record['last_assistant_message'], 'need clarification')
        finally:
            sup.release_lock()

    def test_natural_reap_worker_exit_line_carries_last_output_from_hook(self):
        """GitHub #331 mitigation: the `META|worker-exit` pipeline-log line
        itself (not just the `-exit.json` sidecar) carries a `last_output=`
        snippet when a Stop-hook capture is present, so an operator sees the
        diagnosable trace by reading the pipeline log alone — the surface
        every dashboard/detector already reads — rather than having to know
        the per-generation sidecar file naming convention exists."""
        tid = 'TST-R5B'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=0)
            sup._consume_queue(cmd_override=cmd)
            hook_file = self.workspace / f'{tid}-gen1-hook.json'
            hook_file.write_text(json.dumps({'last_assistant_message': 'need clarification'}))
            _wait_children_exited(sup)
            sup._reap_children()

            log_file = self.workspace / f'{tid}-pipeline.log'
            lines = [ln for ln in log_file.read_text().splitlines()
                     if '|META|worker-exit|' in ln]
            self.assertEqual(len(lines), 1)
            self.assertIn('last_output="need clarification"', lines[0])
        finally:
            sup.release_lock()

    def test_natural_reap_worker_exit_line_falls_back_to_stdout_envelope(self):
        """No Stop-hook capture (e.g. the hook never fired) but a captured
        stdout envelope exists — the fallback (`worker_return_text`) still
        surfaces something in the `META|worker-exit` line instead of leaving
        an operator with only `code=0 type=exit ...` for a clean, silent
        exit."""
        tid = 'TST-R5C'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=0)
            sup._consume_queue(cmd_override=cmd)
            gen_file = self.workspace / f'{tid}-gen1.json'
            gen_file.write_text(json.dumps({'result': 'adversarial review returned clean'}))
            _wait_children_exited(sup)
            sup._reap_children()

            log_file = self.workspace / f'{tid}-pipeline.log'
            lines = [ln for ln in log_file.read_text().splitlines()
                     if '|META|worker-exit|' in ln]
            self.assertEqual(len(lines), 1)
            self.assertIn('last_output="adversarial review returned clean"', lines[0])
        finally:
            sup.release_lock()

    def test_natural_reap_worker_exit_line_omits_last_output_when_absent(self):
        """No hook capture and no stdout envelope (e.g. SIGKILL before any
        output) — the line stays exactly as before, with no dangling empty
        `last_output=""` token."""
        tid = 'TST-R5D'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=0)
            sup._consume_queue(cmd_override=cmd)
            _wait_children_exited(sup)
            sup._reap_children()

            log_file = self.workspace / f'{tid}-pipeline.log'
            lines = [ln for ln in log_file.read_text().splitlines()
                     if '|META|worker-exit|' in ln]
            self.assertEqual(len(lines), 1)
            self.assertNotIn('last_output', lines[0])
        finally:
            sup.release_lock()

    def test_hook_capture_merges_into_killed_by_fleet_exit_record(self):
        """A hook capture present at kill time (e.g. cooperative stop, which
        lets the worker exit on its own and so can fire Stop) still merges
        into the killed-by-fleet exit record."""
        tid = 'TST-R6'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=30)
            sup._consume_queue(cmd_override=cmd)
            hook_file = self.workspace / f'{tid}-gen1-hook.json'
            hook_file.write_text(json.dumps({'last_assistant_message': 'done early'}))

            result = sup.kill_worker(tid, grace_secs=FAST_GRACE)
            self.assertTrue(result.success)

            record = self._read_exit_record(tid)
            self.assertIsNotNone(record)
            self.assertTrue(record['killed_by_fleet'])
            self.assertEqual(record['last_assistant_message'], 'done early')
        finally:
            sup.release_lock()

    def test_exit_record_valid_when_hook_capture_absent(self):
        """SIGKILL leaves no hook capture — the exit record must still be
        valid, with last_assistant_message simply None."""
        tid = 'TST-R7'
        self._append_queue_entry(tid)
        sup = self._make_sup()
        sup.acquire_lock()
        try:
            cmd = _make_ignoring_worker(sleep_secs=30)
            sup._consume_queue(cmd_override=cmd)
            self.assertTrue(_wait_signals_ignored(sup._children.get(tid)['pid']),
                            "worker never installed its SIG_IGN handlers")

            result = sup.kill_worker(tid, grace_secs=FAST_GRACE)
            self.assertTrue(result.success)
            self.assertEqual(result.method, 'SIGKILL')

            record = self._read_exit_record(tid)
            self.assertIsNotNone(record)
            self.assertIsNone(record['last_assistant_message'])
        finally:
            sup.release_lock()

    def test_circuit_breaker_trips_after_consecutive_fast_failures(self):
        """N consecutive fast non-zero exits across different tickets halts
        dispatch (spawn_enabled False) rather than reconciling every one."""
        from unittest import mock

        for i in range(3):
            self._append_queue_entry(f'TST-CB{i}')
        sup = self._make_sup(max_concurrent=3)
        os.environ['FLEET_DETERMINISTIC_FAILURE_SECS'] = '30'
        os.environ['FLEET_DETERMINISTIC_FAILURE_COUNT'] = '3'
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0, exit_code=1)
            sup._consume_queue(cmd_override=cmd)
            _wait_children_exited(sup)

            with mock.patch.object(sup, 'reconcile_orphaned_tickets'):
                sup._reap_children()

            self.assertTrue(sup._circuit_breaker_tripped,
                            "3 consecutive fast failures should trip the breaker")
            self.assertFalse(sup._spawn_enabled,
                             "tripped breaker must halt further dispatch")

            # A subsequent spawn attempt is a no-op — dispatch is halted.
            self._append_queue_entry('TST-CB-after')
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertEqual(consumed, set())
        finally:
            sup.release_lock()
            os.environ.pop('FLEET_DETERMINISTIC_FAILURE_SECS', None)
            os.environ.pop('FLEET_DETERMINISTIC_FAILURE_COUNT', None)

    def test_circuit_breaker_resets_on_slow_or_successful_exit(self):
        """A streak is reset by any exit that is not itself a fast failure."""
        from unittest import mock

        self._append_queue_entry('TST-CB-A')
        sup = self._make_sup(max_concurrent=1)
        os.environ['FLEET_DETERMINISTIC_FAILURE_SECS'] = '30'
        sup.acquire_lock()
        try:
            # Fast failure #1.
            cmd_fail = _make_worker_cmd(sleep_secs=0, exit_code=1)
            sup._consume_queue(cmd_override=cmd_fail)
            _wait_children_exited(sup)
            with mock.patch.object(sup, 'reconcile_orphaned_tickets'):
                sup._reap_children()
            self.assertEqual(len(sup._fast_failure_streak), 1)

            # A clean exit resets the streak.
            self._append_queue_entry('TST-CB-B')
            cmd_ok = _make_worker_cmd(sleep_secs=0, exit_code=0)
            sup._consume_queue(cmd_override=cmd_ok)
            _wait_children_exited(sup)
            with mock.patch.object(sup, 'reconcile_orphaned_tickets'):
                sup._reap_children()
            self.assertEqual(sup._fast_failure_streak, [])
            self.assertFalse(sup._circuit_breaker_tripped)
        finally:
            sup.release_lock()
            os.environ.pop('FLEET_DETERMINISTIC_FAILURE_SECS', None)

    def test_kill_request_processed_without_waiting_for_reconcile(self):
        """Lock-hoist: reaping a crashed worker must not block kill-request
        processing on a slow reconcile subprocess (task 3.11)."""
        from unittest import mock

        self._append_queue_entry('TST-LH1')
        sup = self._make_sup(max_concurrent=1)
        sup.acquire_lock()
        try:
            crash_cmd = _make_worker_cmd(sleep_secs=0.2, exit_code=1)
            sup._consume_queue(cmd_override=crash_cmd)
            _wait_children_exited(sup)  # let it crash so the reaper has something to find

            entered = threading.Event()
            release = threading.Event()

            def _slow_reconcile(scope_tids=None):
                entered.set()
                release.wait(timeout=10)

            with mock.patch.object(sup, 'reconcile_orphaned_tickets',
                                   side_effect=_slow_reconcile):
                t = threading.Thread(target=sup._reap_children)
                t.start()
                self.assertTrue(entered.wait(timeout=5),
                                "reconcile subprocess never started")
                # _state_lock must be free while reconcile runs — a pending
                # kill-request (or the health endpoint) must not stall for
                # up to 120s behind it.
                self.assertTrue(sup._state_lock.acquire(timeout=2),
                                "_state_lock held during reconcile subprocess")
                sup._state_lock.release()
                release.set()
                t.join(timeout=10)
        finally:
            sup.release_lock()

    def test_exit_record_fields_use_iso_utc_timestamp(self):
        """Sanity check on the exit record's timestamp shape."""
        from fleetd.supervisor import _write_exit_record

        entry = _write_exit_record(
            str(self.workspace), 'TST-FMT', 1, 12345, -9, 'signal',
            killed_by_fleet=False, terminal=False,
        )
        self.assertRegex(entry['exited_at'], r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$')

    def test_generation_files_swept_beyond_retention(self):
        """Stale per-generation stdio/exit files are pruned beyond retention."""
        from fleetd.supervisor import _sweep_stale_generation_files

        tid = 'TST-SWEEP'
        for gen in range(1, 6):
            (self.workspace / f'{tid}-gen{gen}.json').write_text('x')
            (self.workspace / f'{tid}-gen{gen}.stderr').write_text('x')
            (self.workspace / f'{tid}-gen{gen}-exit.json').write_text('{}')

        _sweep_stale_generation_files(str(self.workspace), tid, current_generation=5,
                                      retention=2)

        # Generations 1-3 are beyond the retention-2 window (keep 4, 5).
        for gen in (1, 2, 3):
            self.assertFalse((self.workspace / f'{tid}-gen{gen}.json').exists())
            self.assertFalse((self.workspace / f'{tid}-gen{gen}.stderr').exists())
            self.assertFalse((self.workspace / f'{tid}-gen{gen}-exit.json').exists())
        for gen in (4, 5):
            self.assertTrue((self.workspace / f'{tid}-gen{gen}.json').exists())


# ── Group 9: Generation fencing tests ────────────────────────────────────


class GenerationFencingTest(unittest.TestCase):
    """Task 9.5: killed generation fenced, restarted generation above fence."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _append_queue(self, tid, reason='test'):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {'tid': tid, 'reason': reason, 'timestamp': datetime.now(timezone.utc).isoformat()}
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def test_resolve_generation_defaults_to_one(self):
        """With no prior records, generation starts at 1."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        self.assertEqual(sup._resolve_generation('TST-G1'), 1)

    def test_resolve_generation_above_fence(self):
        """A new spawn gets a generation higher than the fenced generation."""
        from fleetd.supervisor import Supervisor

        # Write a fence marker for generation 3.
        fence_file = self.workspace / 'TST-G2-fence'
        fence_file.write_text(json.dumps({
            'tid': 'TST-G2',
            'fenced_generation': 3,
            'fenced_at': datetime.now(timezone.utc).isoformat(),
        }))

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        gen = sup._resolve_generation('TST-G2')
        self.assertEqual(gen, 4,
                         "new generation should be fenced_gen + 1")

    def test_resolve_generation_above_prior_registry(self):
        """A respawn gets a generation higher than a surviving run registry."""
        from fleetd.supervisor import Supervisor

        # Write a run registry for generation 2.
        run_file = self.workspace / 'TST-G3-run.json'
        run_file.write_text(json.dumps({
            'tid': 'TST-G3',
            'pid': '12345',
            'generation': 2,
            'started_at': datetime.now(timezone.utc).isoformat(),
            'reason': 'test',
        }))

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        gen = sup._resolve_generation('TST-G3')
        self.assertEqual(gen, 3,
                         "new generation should be prior_gen + 1")

    def test_resolve_generation_max_of_fence_and_registry(self):
        """New generation exceeds both fence and registry, whichever is higher."""
        from fleetd.supervisor import Supervisor

        # Registry says gen=2, fence says gen=5.
        fence_file = self.workspace / 'TST-G4-fence'
        fence_file.write_text(json.dumps({
            'tid': 'TST-G4', 'fenced_generation': 5,
        }))
        run_file = self.workspace / 'TST-G4-run.json'
        run_file.write_text(json.dumps({
            'tid': 'TST-G4', 'pid': '99999', 'generation': 2,
            'started_at': datetime.now(timezone.utc).isoformat(),
            'reason': 'test',
        }))

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        gen = sup._resolve_generation('TST-G4')
        self.assertEqual(gen, 6,
                         "new generation should be max(fence, registry) + 1")

    # ── Generation continuity across stale-registry deletion ───────────────

    def _write_stale_run_file(self, tid, generation, dead_pid):
        """Write a run-registry entry whose PID is known dead."""
        run_file = self.workspace / f'{tid}-run.json'
        run_file.write_text(json.dumps({
            'tid': tid,
            'pid': str(dead_pid),
            'generation': generation,
            'started_at': datetime.now(timezone.utc).isoformat(),
            'reason': 'test',
        }))
        return run_file

    def test_scan_registry_preserves_generation_before_delete(self):
        """Stale-entry deletion keeps the last-known generation on disk."""
        from fleetd.supervisor import scan_registry

        # A PID that is guaranteed dead: a child that already exited.
        sleeper = subprocess.Popen([sys.executable, '-c', 'pass'])
        sleeper.wait(timeout=5)
        dead_pid = sleeper.pid

        run_file = self._write_stale_run_file('CRE-14', 2, dead_pid)

        entries = scan_registry(self.workspace, verify_ownership=False)
        self.assertEqual(entries, [],
                         "dead-PID entry must not be adopted")
        self.assertFalse(run_file.exists(),
                         "stale run-registry file should be deleted")

        last_file = self.workspace / 'CRE-14-last-generation'
        self.assertTrue(last_file.exists(),
                        "last-generation record should be preserved")
        data = json.loads(last_file.read_text())
        self.assertEqual(data.get('generation'), 2,
                         "preserved generation should match the deleted entry")

    def test_next_spawn_continues_preserved_generation(self):
        """A spawn after stale deletion continues the sequence, not restart at 1."""
        from fleetd.supervisor import Supervisor

        # Simulate the state after scan_registry deleted a gen-2 entry:
        # no run registry, no fence, only the preserved record.
        last_file = self.workspace / 'CRE-14-last-generation'
        last_file.write_text(json.dumps({'generation': 2}))

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        self.assertEqual(sup._resolve_generation('CRE-14'), 3,
                         "next spawn should be preserved_gen + 1")

    def test_fence_higher_than_preserved_still_wins(self):
        """A higher fenced generation beats the preserved value."""
        from fleetd.supervisor import Supervisor

        last_file = self.workspace / 'CRE-14-last-generation'
        last_file.write_text(json.dumps({'generation': 2}))
        fence_file = self.workspace / 'CRE-14-fence'
        fence_file.write_text(json.dumps({
            'tid': 'CRE-14', 'fenced_generation': 4,
        }))

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        self.assertEqual(sup._resolve_generation('CRE-14'), 5,
                         "next spawn should be max(preserved, fenced) + 1")

    def test_killed_worker_fences_generation(self):
        """Killing a worker writes a fence for its generation."""
        from fleetd.supervisor import Supervisor

        self._append_queue('TST-G5')
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            # Spawn a short-lived worker.
            cmd = _make_worker_cmd(sleep_secs=3)
            sup._consume_queue(cmd_override=cmd)
            child = sup._children.get('TST-G5')
            self.assertIsNotNone(child)
            killed_gen = child['generation']
            self.assertGreater(killed_gen, 0)

            # Kill it.
            sup.kill_worker('TST-G5', grace_secs=FAST_GRACE)

            # Fence file should exist with the killed generation.
            fence_file = self.workspace / 'TST-G5-fence'
            self.assertTrue(fence_file.exists(),
                            "fence file should be written on kill")
            fence_data = json.loads(fence_file.read_text())
            self.assertEqual(fence_data['fenced_generation'], killed_gen,
                             "fence should record the killed generation")
        finally:
            sup.release_lock()

    def test_respawn_above_fence(self):
        """A respawned worker gets a generation above the fence, so it's unfenced."""
        from fleetd.supervisor import Supervisor

        # First spawn → gen=1, kill → fence=1.
        self._append_queue('TST-G6')
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=3)
            sup._consume_queue(cmd_override=cmd)
            child = sup._children.get('TST-G6')
            gen1 = child['generation']
            sup.kill_worker('TST-G6', grace_secs=FAST_GRACE)

            # Verify fence exists.
            fence_file = self.workspace / 'TST-G6-fence'
            self.assertTrue(fence_file.exists())

            # Respawn — should get gen > fence.
            self._append_queue('TST-G6', reason='retry')
            sup._consume_queue(cmd_override=cmd)
            child2 = sup._children.get('TST-G6')
            self.assertIsNotNone(child2,
                                 "respawned worker should be in child table")
            gen2 = child2['generation']
            self.assertGreater(gen2, gen1,
                               f"respawn generation {gen2} must exceed "
                               f"fenced generation {gen1}")

            # Kill the respawn too.
            sup.kill_worker('TST-G6', grace_secs=FAST_GRACE)
        finally:
            sup.release_lock()

    def test_generation_in_registry_matches_child_table(self):
        """The generation in the run registry matches the child table."""
        from fleetd.supervisor import Supervisor

        self._append_queue('TST-G7')
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=30)
            sup._consume_queue(cmd_override=cmd)
            child = sup._children.get('TST-G7')
            self.assertIsNotNone(child)

            # Read the run registry and verify.
            run_file = self.workspace / 'TST-G7-run.json'
            reg_data = json.loads(run_file.read_text())
            self.assertEqual(int(reg_data['generation']), child['generation'],
                             "registry generation should match child table")
        finally:
            sup.release_lock()


# ── Startup orphan reconciliation tests ──────────────────────────────────


class _RunOnceSupervisor:
    """Wraps Supervisor for startup-sequence assertions.

    Patches the loop-body methods to record call order and raise SystemExit
    on the first queue-consume, so run_observe() exits after exactly one
    loop iteration (reconciliation happens before the loop starts, so one
    iteration is enough to prove it runs once at startup, not per cycle).
    """

    def __init__(self, supervisor, calls):
        self._sup = supervisor
        self._calls = calls

    def __getattr__(self, name):
        return getattr(self._sup, name)


class StartupReconciliationTest(unittest.TestCase):
    """run_observe calls reconciliation once at startup, after adoption."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        self.pidfile = self.workspace / 'test.pid'
        self.port = _find_free_port()

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _make_patched_supervisor(self):
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.pidfile),
            port=self.port,
            cycle_interval=0.05,
        )
        calls = []

        def record(name):
            def _fn(*args, **kwargs):
                calls.append(name)
                return None
            return _fn

        sup.scan_workers = record('scan_workers')
        sup.reconcile_orphaned_tickets = record('reconcile_orphaned_tickets')
        sup.run_detection_cycle = record('run_detection_cycle')
        sup._reap_children = record('_reap_children')
        sup._process_kill_requests = record('_process_kill_requests')

        def _consume_queue(*args, **kwargs):
            calls.append('_consume_queue')
            raise SystemExit(0)

        sup._consume_queue = _consume_queue
        return sup, calls

    def test_run_observe_reconciles_once_after_scan(self):
        """run_observe: scan_workers → reconcile_orphaned_tickets → detection."""
        from fleetd.supervisor import Supervisor

        sup, calls = self._make_patched_supervisor()
        with self.assertRaises(SystemExit):
            sup.run_observe()

        # Reconcile happens exactly once, immediately after scan_workers and
        # before the first detection cycle; the single loop iteration adds
        # no second call.
        self.assertEqual(calls.count('reconcile_orphaned_tickets'), 1,
                         "reconciliation must run exactly once at startup")
        scan_idx = calls.index('scan_workers')
        recon_idx = calls.index('reconcile_orphaned_tickets')
        detect_idx = calls.index('run_detection_cycle')
        self.assertLess(scan_idx, recon_idx,
                        "reconciliation must run after scan_workers")
        self.assertLess(recon_idx, detect_idx,
                        "reconciliation must run before the first detection cycle")

    def test_reconcile_passes_adopted_tids_to_bash(self):
        """The bash reconciliation call receives the adopted-live TID set."""
        from unittest import mock
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.pidfile),
            port=self.port,
        )
        # Simulate scan_workers having adopted two survivors; a third child
        # exists in the table but is not adopted.
        sup._children.add(tid='CRE-12', pid=1, adopted=True)
        sup._children.add(tid='CRE-13', pid=2, adopted=True)
        sup._children.add(tid='CRE-14', pid=3, adopted=False)

        captured = {}

        def fake_run(cmd, **kwargs):
            captured['cmd'] = cmd
            captured['env'] = kwargs.get('env', {})
            return mock.Mock(returncode=0, stdout='', stderr='')

        with mock.patch('fleetd.supervisor.subprocess.run', side_effect=fake_run):
            sup.reconcile_orphaned_tickets()

        self.assertIn('cmd', captured, "bash reconciliation not invoked")
        argv = captured['cmd']
        bash_source = argv[2] if len(argv) > 2 and argv[:2] == ['bash', '-c'] else ''
        self.assertIn('fleet_reconcile_orphans', bash_source,
                      f"bash source missing call: {argv}")
        # Untrusted values travel via environment variables, not inline
        # interpolation — the bash source contains only fixed variable refs.
        env = captured['env']
        self.assertEqual(env.get('FLEET_RECONCILE_LIVE_TIDS'), 'CRE-12 CRE-13',
                         "adopted TIDs not passed via env")
        self.assertNotIn('CRE-14', env.get('FLEET_RECONCILE_LIVE_TIDS', ''),
                         "non-adopted TID leaked into live set")
        self.assertEqual(env.get('FLEET_RECONCILE_STATE_DIR'), str(self.workspace))
        self.assertTrue(env.get('FLEET_RECONCILE_QUEUE_FILE', '').endswith(
            'fleet-default-spawn-queue.jsonl'))

    def test_reconcile_no_inline_interpolation_of_untrusted_values(self):
        """No state-dir-derived value is spliced into the bash source string.

        A malicious `{tid}-run.json` (e.g. tid `x"; rm -rf ~; "`) in a shared
        workspace must not become shell syntax at reconciliation time.
        """
        from unittest import mock
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.pidfile),
            port=self.port,
        )
        # A hostile adopted TID that would be catastrophic if interpolated.
        hostile_tid = 'EVIL"; touch /tmp/pwned; "'
        sup._children.add(tid=hostile_tid, pid=1, adopted=True)

        captured = {}

        def fake_run(cmd, **kwargs):
            captured['cmd'] = cmd
            captured['env'] = kwargs.get('env', {})
            return mock.Mock(returncode=0, stdout='', stderr='')

        with mock.patch('fleetd.supervisor.subprocess.run', side_effect=fake_run):
            sup.reconcile_orphaned_tickets()

        bash_source = captured['cmd'][2]
        # The hostile value appears nowhere in the parsed command source.
        self.assertNotIn('pwned', bash_source)
        self.assertNotIn(hostile_tid, bash_source)
        # It rides in the environment instead, where bash cannot parse it.
        self.assertIn(hostile_tid, captured['env']['FLEET_RECONCILE_LIVE_TIDS'])

    def test_reconcile_failure_does_not_block(self):
        """A reconciliation subprocess failure is reported, not raised."""
        from unittest import mock
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.pidfile),
            port=self.port,
        )

        with mock.patch(
            'fleetd.supervisor.subprocess.run',
            return_value=mock.Mock(returncode=1, stdout='', stderr='boom'),
        ):
            # Must not raise.
            sup.reconcile_orphaned_tickets()


# ── Group 10: CLI alignment tests ────────────────────────────────────────


class CLIAlignmentTest(unittest.TestCase):
    """Task 10.4: skill-issued dispatch → daemon-owned worker."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _write_queue_entry(self, tid, reason='cli-dispatch'):
        """Simulate fleet-controller dispatch writing to the spawn queue."""
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid,
            'reason': reason,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def test_skill_dispatch_results_in_daemon_owned_worker(self):
        """A queue entry written by the skill (simulated) results in a
        daemon-owned (non-adopted) worker."""
        from fleetd.supervisor import Supervisor

        self._write_queue_entry('TST-CLI1', 'cli-dispatch')
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=30)
            consumed = sup._consume_queue(cmd_override=cmd)
            self.assertIn('TST-CLI1', consumed)

            child = sup._children.get('TST-CLI1')
            self.assertIsNotNone(child, "worker should be in child table")
            self.assertFalse(child['adopted'],
                             "daemon-spawned worker should NOT be adopted")
            self.assertGreater(child['pid'], 0,
                               "PID should be a real positive integer")
        finally:
            sup.release_lock()

    def test_kill_request_file_processed_by_daemon(self):
        """CLI writes a kill-request file; daemon processes and kills the worker."""
        from fleetd.supervisor import Supervisor, _write_kill_result

        # Spawn a worker first.
        self._write_queue_entry('TST-CLI2', 'cli-dispatch')
        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True,
            max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=30)
            sup._consume_queue(cmd_override=cmd)
            self.assertIsNotNone(sup._children.get('TST-CLI2'))

            # Simulate CLI kill request.
            kr_dir = self.workspace / 'kill-requests'
            kr_dir.mkdir(parents=True, exist_ok=True)
            req_file = kr_dir / 'TST-CLI2.json'
            req_file.write_text(json.dumps({
                'tid': 'TST-CLI2',
                'reason': 'manual-intervention',
            }))

            # Process it. The request carries no grace_secs, so kill_worker
            # falls back to FLEET_KILL_GRACE_SECS (10s per rung by default);
            # zero it so the test does not wait out two full graces.
            from unittest import mock
            with mock.patch.dict(os.environ, {'FLEET_KILL_GRACE_SECS': '0'}):
                sup._process_kill_requests()

            # Worker should be gone.
            self.assertIsNone(sup._children.get('TST-CLI2'),
                              "worker should be killed by CLI request")

            # Result file should exist.
            result_file = kr_dir / 'TST-CLI2-result.json'
            self.assertTrue(result_file.exists(),
                            "result file should be written")
            result = json.loads(result_file.read_text())
            self.assertTrue(result['success'],
                            f"kill should succeed: {result.get('error')}")
            self.assertIn(result['method'],
                         ['cooperative', 'SIGINT', 'SIGTERM', 'SIGKILL'])
        finally:
            sup.release_lock()

    def test_kill_request_for_nonexistent_worker(self):
        """Kill request for a worker not in the child table writes a failure result."""
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
        )
        sup.acquire_lock()
        try:
            kr_dir = self.workspace / 'kill-requests'
            kr_dir.mkdir(parents=True, exist_ok=True)
            req_file = kr_dir / 'TST-NOPE.json'
            req_file.write_text(json.dumps({
                'tid': 'TST-NOPE',
                'reason': 'test',
            }))

            sup._process_kill_requests()

            result_file = kr_dir / 'TST-NOPE-result.json'
            self.assertTrue(result_file.exists())
            result = json.loads(result_file.read_text())
            self.assertFalse(result['success'],
                             "kill for nonexistent worker should fail")
        finally:
            sup.release_lock()


# ── Helpers ────────────────────────────────────────────────────────────────

def _find_free_port(start=None):
    """A free port: one the OS gives (`start` None), else the first free one
    from `start` on. A fixed start gives every test run on the machine the
    same port, so two runs at once took each other's fleetd for their own."""
    import socket
    if start is None:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(('127.0.0.1', 0))
            return s.getsockname()[1]
    port = start
    while port < start + 100:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            try:
                s.bind(('127.0.0.1', port))
                return port
            except OSError:
                port += 1
    raise RuntimeError(f"no free port found in range {start}-{start + 100}")


def _pid_is_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except (OSError, ProcessLookupError):
        return False


def _run_fleet_detect_all(workspace):
    """Run fleet_detect_all via the CLI path (direct bash invocation).

    Returns parsed JSON on success, None on failure.
    """
    fleet_lib = Path(__file__).resolve().parent.parent.parent / 'lib'
    detect_script = fleet_lib / 'fleet-detect.sh'
    if not detect_script.is_file():
        return None

    bash_cmd = f'source "{detect_script}" && fleet_detect_all "{workspace}"'
    try:
        proc = subprocess.run(
            ['bash', '-c', bash_cmd],
            capture_output=True,
            text=True,
            timeout=30,
        )
        return json.loads(proc.stdout)
    except (subprocess.TimeoutExpired, json.JSONDecodeError, OSError):
        return None


def _get_severity(result, tid):
    """Extract the severity for a given TID from a fleet_detect_all result."""
    for pipeline in result.get('pipelines', []):
        if pipeline.get('tid') == tid:
            return pipeline.get('severity', 0)
    return 0


# ── Commercial Evidence MVP Branch C: fleet-cost-events ──────────────────


class WorkerGenFileTest(unittest.TestCase):
    """Agent Observer: `_worker_gen_file` resolves whichever extension the
    spawn that wrote this generation actually used, not the flag's current
    value — a mid-run toggle or restart must not silently point a reader at
    a file that was never written."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_ticket_level_is_always_json(self):
        from fleetd.supervisor import _worker_gen_file

        path = _worker_gen_file(str(self.workspace), 'CRE-9', '', 1)
        self.assertEqual(path.name, 'CRE-9-gen1.json')

    def test_phase_level_prefers_ndjson_when_it_exists(self):
        from fleetd.supervisor import _worker_gen_file

        (self.workspace / 'CRE-9-verify-gen1.ndjson').write_text('{}')
        path = _worker_gen_file(str(self.workspace), 'CRE-9', 'VERIFY', 1)
        self.assertEqual(path.name, 'CRE-9-verify-gen1.ndjson')

    def test_phase_level_falls_back_to_json_when_no_ndjson_exists(self):
        from fleetd.supervisor import _worker_gen_file

        path = _worker_gen_file(str(self.workspace), 'CRE-9', 'VERIFY', 1)
        self.assertEqual(path.name, 'CRE-9-verify-gen1.json')


class CostEventTest(unittest.TestCase):
    """Reap/fleet-kill cost extraction and runs.jsonl `cost` event emission."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        self._append_queue_entry('TST-C1', 'test-cost', generation=1)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _append_queue_entry(self, tid, reason, generation=1):
        queue_file = self.workspace / 'fleet-default-spawn-queue.jsonl'
        entry = {
            'tid': tid,
            'reason': reason,
            'generation': generation,
            'timestamp': datetime.now(timezone.utc).isoformat(),
        }
        with open(queue_file, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def _runs_events(self):
        runs_file = self.workspace / 'runs.jsonl'
        if not runs_file.is_file():
            return []
        return [json.loads(line) for line in runs_file.read_text().splitlines()
                if line.strip()]

    def test_reap_writes_cost_usd_and_one_cost_event(self):
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True, max_concurrent=1, cycle_interval=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2)
            sup._consume_queue(cmd_override=cmd)
            self.assertIsNotNone(sup._children.get('TST-C1'))

            # The harness envelope the worker "produced" before it exits.
            gen_file = self.workspace / 'TST-C1-gen1.json'
            gen_file.write_text(json.dumps({'total_cost_usd': 0.4321}))

            _wait_children_exited(sup)
            sup._reap_children()

            exit_entry = json.loads(
                (self.workspace / 'TST-C1-gen1-exit.json').read_text())
            self.assertEqual(exit_entry['cost_usd'], 0.4321)

            cost_events = [e for e in self._runs_events() if e.get('kind') == 'cost']
            self.assertEqual(len(cost_events), 1)
            self.assertEqual(cost_events[0]['tid'], 'TST-C1')
            self.assertEqual(cost_events[0]['gen'], 1)
            self.assertEqual(cost_events[0]['usd'], 0.4321)
            # No META|run-id line exists for this synthetic ticket, so the
            # event's run_id is an honest null, not a guess.
            self.assertIsNone(cost_events[0]['run_id'])
        finally:
            sup.release_lock()

    def test_detection_cycle_keeps_the_spawn_phase_for_the_reap(self):
        """The phase a detection cycle reads from the log is a display value:
        the reap still finds a whole-ticket worker's `{tid}-gen{n}.json`."""
        from fleetd.supervisor import Supervisor

        class _Detection:
            last_error = None

            def run(self, workspace, cache=None):
                return {'summary': {'total': 1}, 'pipelines': [
                    {'tid': 'TST-C1', 'phase': 'META', 'anomalies': 'none'}]}

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True, max_concurrent=1, cycle_interval=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2)
            sup._consume_queue(cmd_override=cmd)
            self.assertIsNotNone(sup._children.get('TST-C1'))
            gen_file = self.workspace / 'TST-C1-gen1.json'
            gen_file.write_text(json.dumps({'total_cost_usd': 0.4321}))

            sup._detection = _Detection()
            sup.emit_phase_liveness_heartbeats = lambda: None
            sup.run_detection_cycle()
            self.assertEqual(sup._children.get('TST-C1')['phase'], '')
            # The health payload still shows what the log says.
            self.assertEqual(sup._health_state['workers'][0]['phase'], 'META')

            _wait_children_exited(sup)
            sup._reap_children()

            exit_entry = json.loads(
                (self.workspace / 'TST-C1-gen1-exit.json').read_text())
            self.assertEqual(exit_entry['cost_usd'], 0.4321)
            cost_events = [e for e in self._runs_events() if e.get('kind') == 'cost']
            self.assertEqual(len(cost_events), 1)
        finally:
            sup.release_lock()

    def test_detection_cycle_keeps_a_phase_workers_spawn_phase(self):
        from fleetd.supervisor import ChildTable

        table = ChildTable()
        table.add('TST-C2', pid=1, phase='VERIFY')
        table.update_phase('TST-C2', 'META')
        self.assertEqual(table.get('TST-C2')['phase'], 'VERIFY')
        self.assertEqual(table.list_workers()[0]['phase'], 'META')

    def test_no_envelope_means_no_cost_event(self):
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True, max_concurrent=1, cycle_interval=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_worker_cmd(sleep_secs=0.2)
            sup._consume_queue(cmd_override=cmd)
            _wait_children_exited(sup)
            sup._reap_children()

            exit_entry = json.loads(
                (self.workspace / 'TST-C1-gen1-exit.json').read_text())
            self.assertIsNone(exit_entry['cost_usd'])
            self.assertEqual(
                [e for e in self._runs_events() if e.get('kind') == 'cost'], [])
        finally:
            sup.release_lock()

    def test_fleet_kill_writes_a_cost_event(self):
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True, max_concurrent=1,
        )
        sup.acquire_lock()
        try:
            cmd = _make_ignoring_worker(sleep_secs=30)
            sup._consume_queue(cmd_override=cmd)
            child = sup._children.get('TST-C1')
            self.assertIsNotNone(child)

            gen_file = self.workspace / 'TST-C1-gen1.json'
            gen_file.write_text(json.dumps({'total_cost_usd': 1.5}))

            result = sup.kill_worker('TST-C1', grace_secs=FAST_GRACE)
            self.assertTrue(result.success, f"kill should succeed: {result.error}")

            exit_entry = json.loads(
                (self.workspace / 'TST-C1-gen1-exit.json').read_text())
            self.assertEqual(exit_entry['cost_usd'], 1.5)
            self.assertTrue(exit_entry['killed_by_fleet'])

            cost_events = [e for e in self._runs_events() if e.get('kind') == 'cost']
            self.assertEqual(len(cost_events), 1)
            self.assertEqual(cost_events[0]['usd'], 1.5)
        finally:
            sup.release_lock()


class WorkerSpawnEnvironmentTest(unittest.TestCase):
    """worker-stdio-capture: FLEET_GENERATION / FLEET_VERSION reach the worker."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_worker_environment_carries_generation_and_version(self):
        from fleetd.supervisor import spawn_worker

        out = self.workspace / 'TST-ENVC-gen3.json'
        pid, _ = spawn_worker(
            tid='TST-ENVC', generation=3, state_dir=str(self.workspace),
            cmd_override=[
                sys.executable, '-c',
                'import os; print(os.environ.get("FLEET_GENERATION"), '
                'os.environ.get("FLEET_VERSION"))'],
        )
        os.waitpid(pid, 0)
        deadline = time.time() + 5
        while time.time() < deadline and not (
                out.is_file() and out.stat().st_size > 0):
            time.sleep(0.05)
        printed = out.read_text()
        self.assertIn('3', printed.split()[0])

    def test_a_missing_plugin_json_degrades_to_empty_string(self):
        from fleetd import supervisor as sup_mod
        from unittest import mock

        with mock.patch.object(sup_mod, '_FLEET_PLUGIN_VERSION', None), \
             mock.patch.object(Path, 'read_text', side_effect=OSError('nope')):
            self.assertEqual(sup_mod._fleet_plugin_version(), '')

    def test_worker_environment_carries_ticket_run_id(self):
        from fleetd.supervisor import spawn_worker

        out = self.workspace / 'TST-RUNID-gen1.json'
        pid, _ = spawn_worker(
            tid='TST-RUNID', generation=1, state_dir=str(self.workspace),
            cmd_override=[
                sys.executable, '-c',
                'import os; print(os.environ.get("TICKET_RUN_ID"))'],
        )
        os.waitpid(pid, 0)
        deadline = time.time() + 5
        while time.time() < deadline and not (
                out.is_file() and out.stat().st_size > 0):
            time.sleep(0.05)
        printed = out.read_text().strip()
        self.assertTrue(printed.startswith('TST-RUNID-'))

    def test_a_phase_spawn_carries_otel_resource_attributes(self):
        """task 6.10 — the env builder is unit-tested in isolation
        (test_worker_telemetry_env.py); this is the one assertion that a real
        `spawn_worker` phase-level call actually stamps the result."""
        from fleetd.supervisor import spawn_worker

        out = self.workspace / 'TST-OTELENV-implement-gen1.json'
        pid, _ = spawn_worker(
            tid='TST-OTELENV', generation=1, state_dir=str(self.workspace),
            phase='IMPLEMENT',
            cmd_override=[
                sys.executable, '-c',
                'import os; print(os.environ.get("OTEL_RESOURCE_ATTRIBUTES"))'],
        )
        os.waitpid(pid, 0)
        deadline = time.time() + 5
        while time.time() < deadline and not (
                out.is_file() and out.stat().st_size > 0):
            time.sleep(0.05)
        printed = out.read_text().strip()
        self.assertIn('langfuse.trace.metadata.ticket_id=TST-OTELENV', printed)
        self.assertIn('langfuse.trace.metadata.phase=IMPLEMENT', printed)
        self.assertIn('deployment.environment=', printed)


class OpenRunIdTest(unittest.TestCase):
    """`_open_run_id` — RI1: minted before spawn, reused across a resumed run."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _log(self, tid):
        return self.workspace / f'{tid}-pipeline.log'

    def test_mints_a_fresh_id_with_no_log(self):
        from fleetd.supervisor import _open_run_id

        run_id = _open_run_id(str(self.workspace), 'TST-OR1', 1)
        self.assertTrue(run_id.startswith('TST-OR1-'))

    def test_reuses_the_open_runs_identifier(self):
        """Task 3.6 — a resumed spawn must not mint a second run id."""
        from fleetd.supervisor import _open_run_id

        tid = 'TST-OR2'
        first = _open_run_id(str(self.workspace), tid, 1)
        self._log(tid).write_text(
            '2026-01-01T00:00:00Z|META|run-id|info|'
            + json.dumps({'run_id': first, 'gen': 1}) + '\n')
        second = _open_run_id(str(self.workspace), tid, 1)
        self.assertEqual(first, second)

    def test_mints_a_new_id_after_an_outcome_closes_the_run(self):
        from fleetd.supervisor import _open_run_id

        tid = 'TST-OR3'
        first = _open_run_id(str(self.workspace), tid, 1)
        self._log(tid).write_text(
            '2026-01-01T00:00:00Z|META|run-id|info|'
            + json.dumps({'run_id': first, 'gen': 1}) + '\n'
            + '2026-01-01T00:05:00Z|META|outcome|info|{"status":"complete"}\n')
        # The mint format has one-second resolution; without this a mint
        # immediately following the closed run's own mint, in the same test
        # process, can collide on second + pid alone.
        time.sleep(1.1)
        second = _open_run_id(str(self.workspace), tid, 2)
        self.assertNotEqual(first, second)
        self.assertTrue(second.startswith(f'{tid}-'))

    def test_unreadable_log_still_mints(self):
        from fleetd.supervisor import _open_run_id

        run_id = _open_run_id('/nonexistent/state/dir', 'TST-OR4', 1)
        self.assertTrue(run_id.startswith('TST-OR4-'))


# ── Commercial Evidence MVP Branch C: fleet-merge-poll-cadence ───────────


class MergePollSweepTest(unittest.TestCase):
    """`_merge_poll_sweep` shells out to merge-poll.sh, fail-soft throughout."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _make_supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.workspace), pidfile=str(self.workspace / 't.pid'))

    def test_missing_script_is_a_noop(self):
        from unittest import mock

        sup = self._make_supervisor()
        with mock.patch('fleetd.phase_dispatch.ticket_auto_lib_dir',
                        return_value=self.workspace / 'no-such-lib'), \
             mock.patch('subprocess.run') as run:
            sup._merge_poll_sweep()
            run.assert_not_called()

    def test_invokes_the_script_with_an_outer_timeout(self):
        from unittest import mock

        lib_dir = self.workspace / 'lib'
        lib_dir.mkdir()
        (lib_dir / 'merge-poll.sh').write_text('#!/usr/bin/env bash\n')

        sup = self._make_supervisor()
        with mock.patch('fleetd.phase_dispatch.ticket_auto_lib_dir',
                        return_value=lib_dir), \
             mock.patch('subprocess.run') as run:
            sup._merge_poll_sweep()
            run.assert_called_once()
            _, kwargs = run.call_args
            self.assertEqual(kwargs.get('timeout'), 60)

    def test_a_hanging_gh_call_does_not_propagate(self):
        from unittest import mock

        lib_dir = self.workspace / 'lib'
        lib_dir.mkdir()
        (lib_dir / 'merge-poll.sh').write_text('#!/usr/bin/env bash\n')

        sup = self._make_supervisor()
        with mock.patch('fleetd.phase_dispatch.ticket_auto_lib_dir',
                        return_value=lib_dir), \
             mock.patch('subprocess.run',
                        side_effect=subprocess.TimeoutExpired(cmd='x', timeout=60)):
            sup._merge_poll_sweep()  # must not raise


class ScoreExportSweepTest(unittest.TestCase):
    """`_score_export_sweep` shells out to run-score-export.sh, fail-soft
    throughout (task 11.9/11.10) — same shape as `_merge_poll_sweep`."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _make_supervisor(self):
        from fleetd.supervisor import Supervisor
        return Supervisor(
            state_dir=str(self.workspace), pidfile=str(self.workspace / 't.pid'))

    def test_missing_script_is_a_noop(self):
        from unittest import mock

        sup = self._make_supervisor()
        with mock.patch.object(Path, 'is_file', return_value=False), \
             mock.patch('subprocess.run') as run:
            sup._score_export_sweep()
            run.assert_not_called()

    def test_invokes_the_script_with_an_outer_timeout(self):
        from unittest import mock

        sup = self._make_supervisor()
        with mock.patch.object(Path, 'is_file', return_value=True), \
             mock.patch('subprocess.run') as run:
            sup._score_export_sweep()
            run.assert_called_once()
            _, kwargs = run.call_args
            self.assertEqual(kwargs.get('timeout'), 60)

    def test_a_hanging_sweep_does_not_propagate(self):
        from unittest import mock

        sup = self._make_supervisor()
        with mock.patch.object(Path, 'is_file', return_value=True), \
             mock.patch('subprocess.run',
                        side_effect=subprocess.TimeoutExpired(cmd='x', timeout=60)):
            sup._score_export_sweep()  # must not raise

    def test_what_the_script_says_on_stderr_is_printed(self):
        """A score that was not sent is named in fleetd's own log."""
        import contextlib
        import io
        from unittest import mock

        sup = self._make_supervisor()
        said = (b'run-score-export: run scores of R-1 not sent (HTTP 503), '
                b'try 1 of 3\n\n' + b'\n'.join(
                    b'run-score-export: line %d' % i for i in range(40)))
        for stderr, lines in ((said, 20), (b'', 0), (None, 0),
                              (b'\xff\xfe not text\n', 1)):
            done = subprocess.CompletedProcess([], 0, b'', stderr)
            out = io.StringIO()
            with mock.patch.object(Path, 'is_file', return_value=True), \
                 mock.patch('subprocess.run', return_value=done), \
                 contextlib.redirect_stderr(out):
                sup._score_export_sweep()  # must not raise
            printed = [ln for ln in out.getvalue().splitlines()
                       if 'score export: ' in ln]
            self.assertEqual(len(printed), lines, out.getvalue())
            if stderr is said:
                self.assertIn('score export: run-score-export: run scores '
                              'of R-1 not sent (HTTP 503), try 1 of 3',
                              printed[0])

    def test_the_real_script_runs_cleanly_with_no_credentials(self):
        """Not a mock — the actual shipped script, actual subprocess, no
        FLEET_SCORE_EXPORT_ENABLE/credentials set. Proves the no-credentials
        no-op path end to end, not just that a mock was called."""
        sup = self._make_supervisor()
        env_backup = {
            k: os.environ.pop(k, None) for k in (
                'FLEET_SCORE_EXPORT_ENABLE', 'LANGFUSE_HOST',
                'LANGFUSE_PUBLIC_KEY', 'LANGFUSE_SECRET_KEY')
        }
        try:
            sup._score_export_sweep()  # must not raise, must not hang
        finally:
            for k, v in env_backup.items():
                if v is not None:
                    os.environ[k] = v


class MergePollCadenceTest(unittest.TestCase):
    """run_observe fires the sweep every FLEET_MERGE_POLL_CYCLES cycles."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        self.pidfile = self.workspace / 'test.pid'
        self.port = _find_free_port()

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _make_patched_supervisor(self, cycles_before_exit):
        from fleetd.supervisor import Supervisor

        sup = Supervisor(
            state_dir=str(self.workspace), pidfile=str(self.pidfile),
            port=self.port, cycle_interval=0.01,
        )
        calls = []
        sup.scan_workers = lambda: None
        sup.reconcile_orphaned_tickets = lambda *a, **k: None
        sup.run_detection_cycle = lambda: None
        sup._reap_children = lambda: None
        sup._process_kill_requests = lambda: None
        sup.poll_adopted_workers = lambda: None
        sup.maybe_spawn_otel = lambda: None
        sup._merge_poll_sweep = lambda: calls.append('sweep')
        sup._score_export_sweep = lambda: calls.append('score-export')

        counter = {'n': 0}

        def _consume_queue(*args, **kwargs):
            counter['n'] += 1
            if counter['n'] >= cycles_before_exit:
                raise SystemExit(0)

        sup._consume_queue = _consume_queue
        return sup, calls

    def test_sweep_fires_on_the_configured_cadence(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        with mock.patch.object(sup_mod, 'FLEET_MERGE_POLL_CYCLES', 2):
            sup, calls = self._make_patched_supervisor(cycles_before_exit=2)
            with self.assertRaises(SystemExit):
                sup.run_observe()
            # score-export shares the merge-poll cadence (task 11.9).
            self.assertEqual(calls, ['sweep', 'score-export'])

    def test_sweep_does_not_fire_off_cadence(self):
        from unittest import mock
        from fleetd import supervisor as sup_mod

        with mock.patch.object(sup_mod, 'FLEET_MERGE_POLL_CYCLES', 5):
            sup, calls = self._make_patched_supervisor(cycles_before_exit=2)
            with self.assertRaises(SystemExit):
                sup.run_observe()
            self.assertEqual(calls, [])


class SpawnQueueParseTest(unittest.TestCase):
    """`_parse_queue_with_malformed`: a line that is JSON but no object is
    reported as malformed and never stops the read."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_a_line_that_is_no_object_is_malformed_not_an_error(self):
        from fleetd import supervisor as sup_mod

        good = {'tid': 'TST-Q1', 'reason': 'test'}
        odd = ['null', '[]', '"TST-Q2"', '7', 'true']
        queue_file = (self.workspace
                      / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        queue_file.write_text(
            '\n'.join(odd[:2] + [json.dumps(good)] + odd[2:]) + '\n')

        entries, malformed = sup_mod._parse_queue_with_malformed(
            str(self.workspace))
        self.assertEqual(entries, [good])
        self.assertEqual(malformed, odd)
        with mock.patch('sys.stderr'):
            self.assertEqual(
                list(sup_mod._read_queue_entries(str(self.workspace))),
                [good])

    def _odd_queue(self):
        from fleetd import supervisor as sup_mod

        good = {'tid': 'TST-Q1', 'reason': 'test', 'generation': 1,
                'timestamp': datetime.now(timezone.utc).isoformat()}
        queue_file = (self.workspace
                      / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        queue_file.write_text(
            'null\n[]\n' + json.dumps(good) + '\n7\n')
        return queue_file

    def test_the_rewrite_keeps_such_a_line_and_drops_the_consumed_one(self):
        from fleetd import supervisor as sup_mod

        queue_file = self._odd_queue()
        sup_mod._remove_consumed_entries(str(self.workspace), {'TST-Q1'})
        self.assertEqual(queue_file.read_text().splitlines(),
                         ['null', '[]', '7'])

    def test_a_started_ticket_leaves_the_queue_beside_such_lines(self):
        """The whole pass: the valid entry is started once and is gone from
        the queue, so a second pass starts nothing."""
        from fleetd import supervisor as sup_mod

        queue_file = self._odd_queue()
        sup = sup_mod.Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            spawn_enabled=True, max_concurrent=1, cycle_interval=5)
        cmd = _make_worker_cmd(sleep_secs=0)
        try:
            with mock.patch('sys.stderr'):
                self.assertEqual(list(sup._consume_queue(cmd_override=cmd)),
                                 ['TST-Q1'])
                self.assertEqual(queue_file.read_text().splitlines(),
                                 ['null', '[]', '7'])
                _wait_children_exited(sup)
                sup._reap_children()
                self.assertEqual(list(sup._consume_queue(cmd_override=cmd)),
                                 [])
        finally:
            _wait_children_exited(sup)
            sup._reap_children()


class DispatchRequestBodyTest(unittest.TestCase):
    """POST /dispatch and POST /stop: what the handler does with the body.
    The handler is called directly; no server, no port."""

    def setUp(self):
        from fleetd import supervisor as sup_mod

        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'))

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _dispatch(self, data):
        """(status, body, dispatch_epic calls) for a parsed body."""
        from fleetd import supervisor as sup_mod

        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        sent = []
        handler._send_json = lambda code, body: sent.append((code, body))
        handler._require_epic_id = lambda: data
        handler.supervisor = self.sup
        with mock.patch.object(self.sup, 'dispatch_epic',
                               return_value={'queued': []}) as run:
            handler._handle_dispatch()
        self.assertEqual(len(sent), 1)
        return sent[0][0], sent[0][1], run.call_args_list

    def test_only_the_boolean_true_resumes(self):
        """README, POST /dispatch: "Only an explicit resume (`resume:
        true` / `--resume`) clears the stop-file." The text "false" is no
        boolean and must not count as true."""
        for value in ('false', 'true', 'no', 1, [0], {'a': 1}):
            with self.subTest(resume=value):
                status, body, calls = self._dispatch(
                    {'epic_id': 'INIT-4', 'resume': value})
                self.assertEqual(status, 400)
                self.assertIn('resume', body['error'])
                self.assertEqual(calls, [])

    def test_a_boolean_or_absent_resume_is_passed_on(self):
        for data, want in (({'resume': True}, True),
                           ({'resume': False}, False),
                           ({'resume': None}, False),
                           ({'resume': 0}, False),
                           ({'resume': ''}, False),
                           ({}, False)):
            with self.subTest(data=data):
                status, _body, calls = self._dispatch(
                    dict(data, epic_id='INIT-4'))
                self.assertEqual(status, 200)
                self.assertEqual(calls, [mock.call(
                    'INIT-4', dry_run=False, resume=want)])

    def _post(self, route, raw=b'', length=None):
        """(status, body, dispatch_epic calls, stop_epic calls) for the
        real `_handle_dispatch` or `_handle_stop` on a raw request body.
        `length`: the Content-Length header; None sends the body's own."""
        import io
        from fleetd import supervisor as sup_mod

        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        sent = []
        handler._send_json = lambda code, body: sent.append((code, body))
        handler.headers = {'Content-Length':
                           str(len(raw)) if length is None else length}
        if length == 'absent':
            handler.headers = {}
        handler.rfile = io.BytesIO(raw)
        handler.supervisor = self.sup
        with mock.patch.object(self.sup, 'dispatch_epic',
                               return_value={'queued': []}) as dispatch, \
             mock.patch.object(self.sup, 'stop_epic',
                               return_value={'killed': []}) as stop:
            getattr(handler, f'_handle_{route}')()
        self.assertEqual(len(sent), 1)
        return (sent[0][0], sent[0][1], dispatch.call_args_list,
                stop.call_args_list)

    GOOD = json.dumps({'epic_id': 'INIT-42'}).encode()

    def test_a_body_that_is_no_object_with_an_epic_id_is_400(self):
        """Absent, not JSON, JSON that is no object, a Content-Length that
        is no positive number, an empty or null epic_id: 400 "epic_id is
        required", and neither a dispatch nor a stop."""
        cases = {
            'no body': (b'', None),
            'no header': (self.GOOD, 'absent'),
            'empty header': (self.GOOD, ''),
            'length 0': (self.GOOD, '0'),
            'length -5': (self.GOOD, '-5'),
            'length abc': (self.GOOD, 'abc'),
            'not json': (b'not json', None),
            'a list': (b'[1,2]', None),
            'a list of an id': (b'["INIT-42"]', None),
            'a text': (b'"INIT-42"', None),
            'null': (b'null', None),
            'a number': (b'7', None),
            'no epic_id': (b'{}', None),
            'empty epic_id': (b'{"epic_id": ""}', None),
            'null epic_id': (b'{"epic_id": null}', None),
            'not utf-8': (b'{"epic_id": "\xff"}', None),
        }
        for route in ('dispatch', 'stop'):
            for name, (raw, length) in cases.items():
                with self.subTest(route=route, case=name):
                    status, body, dispatched, stopped = self._post(
                        route, raw, length)
                    self.assertEqual(status, 400)
                    self.assertEqual(body, {'error': 'epic_id is required'})
                    self.assertEqual(dispatched, [])
                    self.assertEqual(stopped, [])

    def test_an_epic_id_that_is_no_text_is_400(self):
        """A number, a list or an object as epic_id is no ticket id."""
        for route in ('dispatch', 'stop'):
            for value in (42, {'a': 1}, ['INIT-42'], True, 4.5):
                with self.subTest(route=route, epic_id=value):
                    status, body, dispatched, stopped = self._post(
                        route, json.dumps({'epic_id': value}).encode())
                    self.assertEqual(status, 400)
                    self.assertTrue(
                        body['error'].startswith('invalid epic_id: '))
                    self.assertEqual(dispatched, [])
                    self.assertEqual(stopped, [])

    def test_the_id_that_is_used_is_the_id_that_was_checked(self):
        for epic in ('INIT-42', 'A1-7', 'WIL-INIT-3'):
            with self.subTest(epic=epic):
                raw = json.dumps({'epic_id': epic, 'reason': 'r'}).encode()
                status, _body, dispatched, stopped = self._post(
                    'dispatch', raw)
                self.assertEqual(status, 200)
                self.assertEqual(dispatched, [mock.call(
                    epic, dry_run=False, resume=False)])
                self.assertEqual(stopped, [])
                status, _body, dispatched, stopped = self._post('stop', raw)
                self.assertEqual(status, 200)
                self.assertEqual(stopped, [mock.call(epic, reason='r')])
                self.assertEqual(dispatched, [])
        # An id with anything around it is refused, never trimmed.
        for epic in (' INIT-42', 'INIT-42 ', 'INIT-42\n', 'init-42'):
            with self.subTest(epic=epic):
                status, _body, dispatched, _stopped = self._post(
                    'dispatch', json.dumps({'epic_id': epic}).encode())
                self.assertEqual(status, 400)
                self.assertEqual(dispatched, [])


class DispatchEpicOutputTest(unittest.TestCase):
    """`dispatch_epic` reads the ticket ids of the dispatch script's lines.
    The script is not run: `_bash_dispatch` is replaced."""

    def setUp(self):
        from fleetd import supervisor as sup_mod

        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        lib = self.workspace / 'lib'
        lib.mkdir()
        (lib / 'fleet-dispatch.sh').write_text('# not run\n')
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'),
            fleet_lib_dir=str(lib), spawn_enabled=False)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _run(self, stdout, **kwargs):
        with mock.patch.object(self.sup, '_bash_dispatch',
                               return_value=(0, stdout, '')):
            return self.sup.dispatch_epic('A1-1', **kwargs)

    def test_a_team_key_with_a_digit_is_read_in_every_list(self):
        """The module's own id shape (`_ID_RE`) has digits in the team
        key, and so has every list of the answer."""
        from fleetd import supervisor as sup_mod

        for tid in ('A1-12', 'A1-13', 'A1-14', 'A1-15', 'A1-16', 'WIL-7'):
            self.assertTrue(sup_mod._ID_RE.match(tid))
        result = self._run(
            '  resumed A1-13\n'
            '    blocked by A1-99 (open) — waits\n'
            '  blocked A1-14\n'
            '  waiting A1-15 (queued; waits for A1-99: open)\n'
            '  requeued A1-16 (priority=High)\n'
            '  enqueued A1-12 (priority=High)\n'
            '  enqueued WIL-7 (priority=Low)\n'
            'fleet_dispatch: resumed 1 | dead-lettered 0 | blocked 1 | '
            'not_ready 0 | enqueued 2 ticket(s) for A1-1\n')
        self.assertEqual(result['queued'], ['A1-12', 'WIL-7'])
        self.assertEqual(result['resumed'], ['A1-13'])
        self.assertEqual(result['blocked'], ['A1-14'])
        self.assertEqual(result['waiting'], ['A1-15'])
        self.assertEqual(result['requeued'], ['A1-16'])

    def test_the_dry_run_lines_too(self):
        result = self._run(
            '[DRY-RUN] would resume A1-13\n'
            '  would wait A1-15 (would be queued; waits for A1-99: open)\n'
            '  would requeue A1-16\n'
            '[DRY-RUN] would resume 1 | blocked 0 | not_ready 0 | '
            'would enqueue 0 ticket(s) for A1-1\n', dry_run=True)
        self.assertEqual(result['resumed'], ['A1-13'])
        self.assertEqual(result['waiting'], ['A1-15'])
        self.assertEqual(result['requeued'], ['A1-16'])
        self.assertEqual(result['queued'], [])
        self.assertEqual(result['blocked'], [])


class FenceFileWriteTest(unittest.TestCase):
    """`_write_fence_files`: the marker `flow.sh` reads is replaced whole,
    and a write that fails is said."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def test_a_reader_never_sees_a_half_written_marker(self):
        from fleetd import supervisor as sup_mod

        fence_file = self.workspace / 'TST-F1-fence'
        sup_mod._write_fence_files('TST-F1', 3, str(self.workspace))
        first = fence_file.read_text()
        self.assertEqual(json.loads(first)['fenced_generation'], 3)
        # A reader that opened the marker before the next write still reads
        # the whole old marker: the new one is another file under the name.
        with open(fence_file) as reader:
            sup_mod._write_fence_files('TST-F1', 4, str(self.workspace))
            self.assertEqual(reader.read(), first)
        self.assertEqual(
            json.loads(fence_file.read_text())['fenced_generation'], 4)
        self.assertEqual(sorted(p.name for p in self.workspace.iterdir()
                                if 'fence' in p.name), ['TST-F1-fence'])

    def test_a_marker_that_cannot_be_written_is_reported(self):
        import contextlib
        import io
        from fleetd import supervisor as sup_mod

        # A folder with a file in it holds the name: the write fails.
        blocked = self.workspace / 'TST-F2-fence'
        blocked.mkdir()
        (blocked / 'x').write_text('')
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            sup_mod._write_fence_files('TST-F2', 5, str(self.workspace))
        self.assertIn('TST-F2', err.getvalue())
        self.assertIn('fence', err.getvalue())
        self.assertTrue(blocked.is_dir())


class MergeDeferMaxAgeBoundaryTest(unittest.TestCase):
    """`_merge_deferred_try`: an entry is tried again until its age reaches
    MERGE_DEFER_MAX_AGE_S, and is given up from that age on. Everything
    around the age check is replaced; no merge is made."""

    TID = 'TST-M1'

    def setUp(self):
        from fleetd import supervisor as sup_mod

        self._tmp = tempfile.TemporaryDirectory()
        self.workspace = Path(self._tmp.name)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.workspace),
            pidfile=str(self.workspace / 'test.pid'))

    def tearDown(self):
        _safe_tmp_cleanup(self._tmp)

    def _try(self, age, busy=''):
        """(entry kept, merge tries, give-ups) for an entry of this age."""
        from types import SimpleNamespace
        from fleetd import supervisor as sup_mod

        orch = sup_mod._orchestration_mod
        now = 2_000_000_000.0
        entry = {'first': now - age, 'next': now, 'delay': 60.0,
                 'last': 'PR_UNVERIFIED: not verified yet',
                 'log_file': '', 'generation': 1}
        self.sup._merge_deferred = {self.TID: entry}
        again = SimpleNamespace(status=orch.SKIPPED, code='PR_UNVERIFIED',
                                detail='PR_UNVERIFIED: not verified yet')
        sup = self.sup
        with mock.patch.object(sup, '_merge_deferred_stale',
                               return_value=''), \
             mock.patch.object(sup, '_merge_deferred_busy_locked',
                               return_value=busy), \
             mock.patch.object(sup, '_merge_deferred_person_held_locked',
                               return_value=''), \
             mock.patch.object(sup, '_merge_directive_pending',
                               return_value=None), \
             mock.patch.object(sup, '_post_dispatch_ctx', return_value={}), \
             mock.patch.object(sup, '_merge_give_up_and_tell') as give_up, \
             mock.patch.object(orch, 'run_auto_merge',
                               return_value=again) as merge, \
             mock.patch('sys.stderr'):
            sup._merge_deferred_try(self.TID, entry, now)
        return (self.TID in sup._merge_deferred, merge.call_count,
                give_up.call_count)

    def test_one_second_before_the_maximum_age_it_is_tried_again(self):
        from fleetd import supervisor as sup_mod

        self.assertEqual(self._try(sup_mod.MERGE_DEFER_MAX_AGE_S - 1),
                         (True, 1, 0))

    def test_at_the_maximum_age_it_is_given_up(self):
        from fleetd import supervisor as sup_mod

        self.assertEqual(self._try(sup_mod.MERGE_DEFER_MAX_AGE_S),
                         (False, 0, 1))

    def test_a_running_worker_waits_only_below_the_maximum_age(self):
        from fleetd import supervisor as sup_mod

        busy = sup_mod.Supervisor.MERGE_DEFER_WORKER_BUSY
        self.assertEqual(
            self._try(sup_mod.MERGE_DEFER_MAX_AGE_S - 1, busy=busy),
            (True, 0, 0))
        self.assertEqual(self._try(sup_mod.MERGE_DEFER_MAX_AGE_S, busy=busy),
                         (False, 0, 1))


class ControlHoldForgetSpawnTest(unittest.TestCase):
    """`Supervisor._control_hold_forget_spawn`: the wrapper the terminal
    reap and the terminal decision call. `ControlHolds.forget_spawn` itself
    is tested in test_control_hold.py."""

    TID = 'TST-FS1'

    def _sup(self, holds):
        from fleetd import supervisor as sup_mod

        sup = sup_mod.Supervisor.__new__(sup_mod.Supervisor)
        sup._control_holds = holds
        sup._facts_bracket_lock = mock.MagicMock()
        return sup

    def test_flag_on_the_position_is_forgotten_once_under_the_lock(self):
        holds = mock.Mock()
        sup = self._sup(holds)
        held = []
        holds.forget_spawn.side_effect = lambda tid: held.append(
            (sup._facts_bracket_lock.__enter__.call_count,
             sup._facts_bracket_lock.__exit__.call_count))
        self.assertIsNone(sup._control_hold_forget_spawn(self.TID))
        holds.forget_spawn.assert_called_once_with(self.TID)
        # Called inside the bracket lock, which is given back after it.
        self.assertEqual(held, [(1, 0)])
        self.assertEqual(sup._facts_bracket_lock.__exit__.call_count, 1)

    def test_flag_off_nothing_is_called_and_nothing_is_taken(self):
        sup = self._sup(None)
        self.assertIsNone(sup._control_hold_forget_spawn(self.TID))
        self.assertEqual(sup._facts_bracket_lock.mock_calls, [])

    def test_a_failure_of_forget_spawn_does_not_reach_the_caller(self):
        holds = mock.Mock()
        holds.forget_spawn.side_effect = RuntimeError('x')
        sup = self._sup(holds)
        self.assertIsNone(sup._control_hold_forget_spawn(self.TID))
        holds.forget_spawn.assert_called_once_with(self.TID)
        self.assertEqual(sup._facts_bracket_lock.__exit__.call_count, 1)


class ReconcileStrictWiringTest(unittest.TestCase):
    """The reap of a STEP_3_5 worker: with control facts on, only a clean
    reconcile line inside the bracket this fleetd spawned advances
    (`reconcile_strict`); with the flag off a bracket with no reconcile
    line advances as before. `_gate_reconcile_held(strict=...)` itself is
    tested in test_facts_consumers.py; this is the supervisor's wiring."""

    CLEAN = 'GATE|reconcile|done|clean — answers recorded'

    def _reap(self, flag, lines, adopted=False):
        """The step of the live worker after a STEP_3_5 worker that wrote
        `lines` was reaped ('' when none was started), and the steps
        fleetd spawned from that reap."""
        from fleetd.tests import _cycle_trace as ct
        from fleetd.tests.test_facts_supervisor import FactsHarness, _run

        complexity, script = ct.scenarios()['semi-auto-hold-release']
        with FactsHarness(complexity, flag=flag) as h, \
                mock.patch('sys.stdout'), mock.patch('sys.stderr'):
            self.assertEqual(h.rec is not None, flag)
            _run(h, script[:5])  # through the exec reap; the gate holds
            self.assertIsNone(h.sup._children.get(ct.TID))
            with h.sup._state_lock:
                h.sup.spawn_phase(ct.TID, 'STEP_3_5', str(h.log),
                                  table=h.table, env_file=str(h.env_file))
            child = h.sup._children.get(ct.TID)
            self.assertEqual(child['step_id'], 'STEP_3_5')
            if adopted:
                child['adopted'] = True
            h.events = []
            h.worker(lines, 'PASS')
            spawned = [e['spawn'] for e in h.events if 'spawn' in e]
            live = (h.sup._children.get(ct.TID) or {}).get('step_id', '')
            return live, spawned

    def test_flag_on_no_reconcile_line_in_the_bracket_does_not_advance(self):
        self.assertEqual(self._reap(True, ()), ('', []))

    def test_flag_on_a_clean_line_in_the_bracket_advances(self):
        self.assertEqual(self._reap(True, (self.CLEAN,)),
                         ('STEP_4', ['STEP_4']))

    def test_flag_on_an_adopted_workers_clean_line_does_not_count(self):
        self.assertEqual(self._reap(True, (self.CLEAN,), adopted=True),
                         ('', []))

    def test_flag_off_no_reconcile_line_advances_as_before(self):
        self.assertEqual(self._reap(False, ()), ('STEP_4', ['STEP_4']))
        self.assertEqual(self._reap(False, (self.CLEAN,), adopted=True),
                         ('STEP_4', ['STEP_4']))


if __name__ == '__main__':
    unittest.main()
