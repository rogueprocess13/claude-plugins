"""Stopping a worker that a restarted fleetd adopted, shown on real processes.

A worker is "adopted" when fleetd finds it in a run record at start: fleetd
did not fork it, so it is not fleetd's child. Each test here starts such a
process as a grandchild of the test (a middle process starts it in its own
session and exits), lets a `Supervisor` adopt it with `scan_workers`, and
then asks that supervisor to stop it.

Also here: what a zombie of another parent reads as, and a start by a fleetd
whose own standard descriptors are closed.
"""
import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from datetime import datetime
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

PY = sys.executable
ROOT = str(Path(__file__).resolve().parent.parent.parent)

# Each script takes the ticket id as its one argument and does nothing with
# it: the ownership check looks for the id on the command line.
SLEEPER = 'import time\nwhile True:\n    time.sleep(0.05)\n'
IGNORES_INT = ('import signal, time\n'
               'signal.signal(signal.SIGINT, signal.SIG_IGN)\n'
               'while True:\n    time.sleep(0.05)\n')
IGNORES_INT_AND_TERM = ('import signal, time\n'
                        'signal.signal(signal.SIGINT, signal.SIG_IGN)\n'
                        'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
                        'while True:\n    time.sleep(0.05)\n')

# The ownership check allows a process that started up to 5 s before the
# stamp it is compared with. A worker older than this is past that window.
OLDER_THAN_SECS = 6.0


def _state(pid):
    """The process state letter from /proc, or None when there is no entry."""
    try:
        stat = Path(f'/proc/{pid}/stat').read_text()
    except OSError:
        return None
    return stat[stat.rfind(')') + 2:].split()[0]


def _gone(pid, timeout=5.0):
    """True once `pid` does not exist or is a zombie."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if _state(pid) in (None, 'Z'):
            return True
        time.sleep(0.02)
    return False


class _Base(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.state_dir = Path(self._tmp.name).resolve()
        # The pipeline log lives in the state dir, whatever the caller's
        # own environment says.
        env = mock.patch.dict(os.environ, {
            'FLEET_PIPELINE_LOG_DIR': str(self.state_dir),
            'FLEET_STATE_DIR': str(self.state_dir)})
        env.start()
        self.addCleanup(env.stop)

    def grandchild(self, script, tid):
        """Start `script` as a process that is not a child of this test and
        leads its own session. Returns its pid."""
        middle = ('import subprocess, sys\n'
                  'p = subprocess.Popen(\n'
                  '    [sys.executable, "-c", sys.argv[1], sys.argv[2]],\n'
                  '    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,\n'
                  '    stderr=subprocess.DEVNULL, start_new_session=True)\n'
                  'print(p.pid, flush=True)\n')
        out = subprocess.run([PY, '-c', middle, script, tid],
                             capture_output=True, text=True, timeout=30)
        pid = int(out.stdout.strip())

        def stop():
            # The group and the process: a process that has not reached its
            # own group yet has no group to signal.
            for send in (os.killpg, os.kill):
                try:
                    send(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
        self.addCleanup(stop)
        with self.assertRaises(ChildProcessError):
            os.waitpid(pid, os.WNOHANG)
        return pid

    def record(self, tid, pid, ticks=True, generation=1):
        """The run record fleetd writes at a spawn, stamped now."""
        sup_mod._write_run_registry(
            str(self.state_dir), tid, pid, generation, reason='test',
            start_ticks=spawn_backend.read_start_ticks(pid) if ticks else None)
        return json.loads((self.state_dir / f'{tid}-run.json').read_text())

    def restarted_fleetd(self):
        """A supervisor that has just started over this state dir."""
        sup = sup_mod.Supervisor(state_dir=str(self.state_dir),
                                 pidfile=str(self.state_dir / 'test.pid'))
        sup.scan_workers()
        return sup

    def exit_records(self):
        return sorted(p.name for p in self.state_dir.glob('*-exit.json'))

    def log_text(self, tid):
        try:
            return (self.state_dir / f'{tid}-pipeline.log').read_text()
        except OSError:
            return ''


class KillAfterAdoption(_Base):

    def test_a_worker_older_than_five_seconds_is_really_stopped(self):
        tid = 'TST-OLD1'
        pid = self.grandchild(IGNORES_INT, tid)
        record = self.record(tid, pid)
        time.sleep(OLDER_THAN_SECS)
        sup = self.restarted_fleetd()

        child = sup._children.get(tid)
        self.assertIsNotNone(child)
        self.assertTrue(child['adopted'])
        # The start is the run record's; the adoption has its own time.
        started = datetime.fromisoformat(child['started_at'])
        adopted = datetime.fromisoformat(child['adopted_at'])
        self.assertEqual(
            started,
            datetime.fromisoformat(record['started_at'].replace('Z', '+00:00')))
        self.assertGreaterEqual((adopted - started).total_seconds(),
                                OLDER_THAN_SECS - 1.0)

        result = sup.kill_worker(tid, grace_secs=0.3)

        # It did not read the stop files and ignored SIGINT.
        self.assertTrue(result.success, result.error)
        self.assertEqual(result.method, 'SIGTERM')
        self.assertTrue(_gone(pid))
        self.assertIsNone(sup._children.get(tid))
        exit_record = json.loads(
            (self.state_dir / f'{tid}-gen1-exit.json').read_text())
        self.assertTrue(exit_record['killed_by_fleet'])
        self.assertEqual(exit_record['exit_type'], 'SIGTERM')
        self.assertIn('type=SIGTERM gen=1 killed_by_fleet=true',
                      self.log_text(tid))

    def test_a_record_without_start_ticks_is_pinned_for_the_whole_ladder(self):
        tid = 'TST-NOTICKS1'
        pid = self.grandchild(IGNORES_INT_AND_TERM, tid)
        record = self.record(tid, pid, ticks=False)
        self.assertNotIn('start_ticks', record)
        own_ticks = spawn_backend.read_start_ticks(pid)
        time.sleep(OLDER_THAN_SECS)
        sup = self.restarted_fleetd()
        self.assertIsNotNone(sup._children.get(tid))

        backend = spawn_backend.get()
        with mock.patch.object(backend, 'signal',
                               wraps=backend.signal) as sent, \
                mock.patch.object(sup_mod, 'KILL_SIGKILL_WAIT_SECS', 0.5):
            result = sup.kill_worker(tid, grace_secs=0.2)

        self.assertTrue(result.success, result.error)
        self.assertEqual(result.method, 'SIGKILL')
        self.assertTrue(_gone(pid))
        self.assertEqual(
            [call.args[1] for call in sent.call_args_list],
            [signal.SIGINT, signal.SIGTERM, signal.SIGKILL])
        for call in sent.call_args_list:
            handle = call.args[0]
            self.assertFalse(handle.child)
            self.assertEqual(handle.start_ticks, own_ticks)

    def test_a_pid_reused_during_the_ladder_gets_no_signal(self):
        # No start ticks on record. The ticks are read once at the start; a
        # later read that differs means the pid names another process.
        tid = 'TST-NOTICKS2'
        pid = self.grandchild(SLEEPER, tid)
        self.record(tid, pid, ticks=False)
        own_ticks = spawn_backend.read_start_ticks(pid)
        reads = []

        def read(asked):
            reads.append(asked)
            # The two reads before the first rung (the pin, and the check
            # that the worker is there) see the worker; later ones do not.
            return own_ticks if len(reads) <= 2 else own_ticks + 1

        backend = spawn_backend.get()
        with mock.patch.object(spawn_backend, 'read_start_ticks', read), \
                mock.patch.object(backend, 'signal',
                                  wraps=backend.signal) as sent, \
                mock.patch.object(spawn_backend.os, 'killpg') as killpg:
            result = sup_mod.kill_worker(tid, pid, 1, self.state_dir,
                                         grace_secs=0.05)
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'cooperative')
        sent.assert_not_called()
        killpg.assert_not_called()
        self.assertFalse(_gone(pid, timeout=0.2))

    def test_a_reused_pid_gets_nothing_and_is_not_a_fleet_kill(self):
        tid = 'TST-REUSED1'
        pid = self.grandchild(SLEEPER, tid)
        record = self.record(tid, pid, generation=4)
        sup = self.restarted_fleetd()
        self.assertIsNotNone(sup._children.get(tid))
        # The worker died and its number went to another process: the same
        # pid, other start ticks.
        record['start_ticks'] = str(int(record['start_ticks']) + 1)
        (self.state_dir / f'{tid}-run.json').write_text(json.dumps(record))

        backend = spawn_backend.get()
        started = time.monotonic()
        with mock.patch.object(backend, 'signal',
                               wraps=backend.signal) as sent:
            result = sup.kill_worker(tid, grace_secs=5)

        self.assertLess(time.monotonic() - started, 2.0)  # no grace waited
        self.assertTrue(result.success)
        self.assertEqual(result.method, 'already-gone')
        sent.assert_not_called()
        self.assertFalse(_gone(pid, timeout=0.3))  # the stranger lives
        # Not a fleet kill: no exit record, no worker-exit line, no fence,
        # no stop file.
        self.assertEqual(self.exit_records(), [])
        self.assertNotIn('worker-exit', self.log_text(tid))
        self.assertFalse((self.state_dir / f'{tid}-fence').exists())
        self.assertEqual(list(self.state_dir.glob('ticket-auto-*-stop')), [])
        # Dropped as the adopted-worker poll drops a worker that is gone, so
        # the ticket is one with no worker for orphan reconciliation.
        self.assertIsNone(sup._children.get(tid))
        self.assertFalse((self.state_dir / f'{tid}-run.json').exists())
        self.assertEqual(
            json.loads((self.state_dir / f'{tid}-last-generation').read_text()),
            {'generation': 4})

    def test_a_reused_pid_stays_an_incomplete_ticket_for_reconciliation(self):
        # What recovery reads after such a kill: a log with no outcome and
        # no line that says fleet stopped the worker.
        tid = 'TST-REUSED2'
        log = self.state_dir / f'{tid}-pipeline.log'
        log.write_text('2026-01-01T00:00:00Z|META|schema|info|1\n'
                       '2026-01-01T00:00:01Z|IMPLEMENT|implement|waiting|x\n')
        before = log.read_text()
        pid = self.grandchild(SLEEPER, tid)
        record = self.record(tid, pid)
        sup = self.restarted_fleetd()
        record['start_ticks'] = str(int(record['start_ticks']) + 1)
        (self.state_dir / f'{tid}-run.json').write_text(json.dumps(record))

        result = sup.kill_worker(tid, grace_secs=5)

        self.assertEqual(result.method, 'already-gone')
        self.assertEqual(log.read_text(), before)
        self.assertFalse(sup_mod._log_reached_terminal(str(self.state_dir),
                                                       tid))


class KillHoldsTheStateLock(_Base):

    def test_one_kill_request_holds_the_lock_for_the_whole_ladder(self):
        # Kill requests are processed on the main loop, one after another,
        # each under the state lock. A worker that ignores everything costs
        # three graces plus the wait after SIGKILL.
        tid = 'TST-HOLD1'
        grace = 0.5
        pid = self.grandchild(IGNORES_INT_AND_TERM, tid)
        self.record(tid, pid)
        sup = self.restarted_fleetd()
        requests = self.state_dir / 'kill-requests'
        requests.mkdir()
        (requests / f'{tid}.json').write_text(json.dumps(
            {'reason': 'test', 'grace_secs': grace}))

        refused = []

        def probe():
            time.sleep(grace)  # the ladder is in its first wait
            got = sup._state_lock.acquire(timeout=0.1)
            if got:
                sup._state_lock.release()
            refused.append(not got)

        watcher = threading.Thread(target=probe)
        watcher.start()
        started = time.monotonic()
        sup._process_kill_requests()
        held = time.monotonic() - started
        watcher.join()

        expected = 3 * grace + sup_mod.KILL_SIGKILL_WAIT_SECS
        self.assertGreaterEqual(held, expected)
        self.assertLess(held, expected + 1.5)
        self.assertEqual(refused, [True])
        answer = json.loads((requests / f'{tid}-result.json').read_text())
        self.assertTrue(answer['success'])
        self.assertEqual(answer['method'], 'SIGKILL')
        self.assertTrue(_gone(pid))


class ZombieOfAnotherParent(_Base):
    """A process that has exited and waits for its own parent to take the
    exit. fleetd cannot take it, so for fleetd it is gone."""

    def zombie(self):
        proc = subprocess.Popen(['true'])
        self.addCleanup(proc.wait)
        deadline = time.monotonic() + 5.0
        while _state(proc.pid) != 'Z':
            self.assertLess(time.monotonic(), deadline, 'no zombie appeared')
            time.sleep(0.01)
        return proc.pid

    def test_the_zombie_rule(self):
        pid = self.zombie()
        os.kill(pid, 0)  # the pid still exists
        self.assertTrue(spawn_backend._is_zombie(pid))
        backend = spawn_backend.get()
        ticks = spawn_backend.read_start_ticks(pid)
        self.assertIsNotNone(ticks)
        self.assertFalse(
            backend.alive(spawn_backend.Handle(pid, ticks, child=False)))
        self.assertFalse(
            backend.alive(spawn_backend.Handle(pid, None, child=False)))
        self.assertFalse(sup_mod._pid_is_alive(pid))

    def test_a_running_process_and_a_missing_one_are_not_zombies(self):
        self.assertFalse(spawn_backend._is_zombie(os.getpid()))
        proc = subprocess.Popen(['true'])
        proc.wait()
        self.assertFalse(spawn_backend._is_zombie(proc.pid))

    def test_a_kill_of_an_adopted_zombie_reads_as_already_gone(self):
        tid = 'TST-ZOMBIE1'
        pid = self.zombie()
        sup = sup_mod.Supervisor(state_dir=str(self.state_dir),
                                 pidfile=str(self.state_dir / 'test.pid'))
        sup._children.add(tid, pid=pid, generation=2, adopted=True)
        (self.state_dir / f'{tid}-run.json').write_text(json.dumps({
            'tid': tid, 'pid': str(pid), 'generation': 2,
            'start_ticks': str(spawn_backend.read_start_ticks(pid))}))
        started = time.monotonic()
        result = sup.kill_worker(tid, grace_secs=5)
        self.assertLess(time.monotonic() - started, 2.0)
        self.assertEqual(result.method, 'already-gone')
        self.assertEqual(self.exit_records(), [])
        self.assertIsNone(sup._children.get(tid))


class StartWithClosedDescriptors(_Base):
    """A fleetd that was itself started with a standard descriptor closed."""

    # What the started process sees on its three standard descriptors.
    CHILD = (
        'import os, sys\n'
        'def link(n):\n'
        '    try:\n'
        '        return os.readlink("/proc/self/fd/%d" % n)\n'
        '    except OSError:\n'
        '        return "closed"\n'
        'text = " ".join(link(n) for n in (0, 1, 2))\n'
        'with open(sys.argv[1], "w") as f:\n'
        '    f.write(text)\n'
    )
    # A stand-in for fleetd: closes the named descriptors, then starts CHILD.
    SCRIPT = (
        'import fcntl, os, sys\n'
        'sys.path.insert(0, sys.argv[1])\n'
        'from fleetd import spawn_backend\n'
        'out = os.open(sys.argv[3], os.O_WRONLY | os.O_CREAT, 0o600)\n'
        'err = os.open(sys.argv[3] + ".err", os.O_WRONLY | os.O_CREAT, 0o600)\n'
        'out = fcntl.fcntl(out, fcntl.F_DUPFD, 10)\n'
        'err = fcntl.fcntl(err, fcntl.F_DUPFD, 10)\n'
        'for n in sys.argv[2].split(","):\n'
        '    os.close(int(n))\n'
        'given = sys.argv[4] == "given"\n'
        'spec = spawn_backend.LaunchSpec(\n'
        '    spawn_backend.KIND_WORKER,\n'
        '    [sys.executable, "-c", sys.argv[5], sys.argv[3] + ".seen"],\n'
        '    {"PATH": os.environ.get("PATH", "/usr/bin:/bin")},\n'
        '    stdout_fd=out if given else None,\n'
        '    stderr_fd=err if given else None)\n'
        'handle = spawn_backend.LocalBackend().start(spec)\n'
        '_, status = os.waitpid(handle.pid, 0)\n'
        'os._exit(os.waitstatus_to_exitcode(status))\n'
    )

    def start(self, closed, given):
        out = self.state_dir / 'out'
        done = subprocess.run(
            [PY, '-c', self.SCRIPT, ROOT, closed, str(out),
             'given' if given else 'none', self.CHILD],
            capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stderr)
        return (self.state_dir / 'out.seen').read_text().split()

    def test_descriptor_zero_closed(self):
        seen = self.start('0', given=True)
        self.assertEqual(seen[0], '/dev/null')
        self.assertEqual(seen[1], str(self.state_dir / 'out'))
        self.assertEqual(seen[2], str(self.state_dir / 'out.err'))

    def test_all_three_closed_and_no_output_file_given(self):
        # Nothing to inherit and nothing given: the null device on all
        # three, so the file the process opens itself is not its stdout.
        self.assertEqual(self.start('0,1,2', given=False),
                         ['/dev/null', '/dev/null', '/dev/null'])

    def test_output_closed_but_given(self):
        seen = self.start('0,1,2', given=True)
        self.assertEqual(seen, ['/dev/null', str(self.state_dir / 'out'),
                                str(self.state_dir / 'out.err')])


if __name__ == '__main__':
    unittest.main()
