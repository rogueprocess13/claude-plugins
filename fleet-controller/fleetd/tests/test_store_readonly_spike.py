"""Spike: can a process that cannot write the store's directory read
fleetd's store? (control-state-split, design D9.)

Why it is asked. The store (`fleet-state.db`, write-ahead mode) is a control
file a worker reads: the Stop hooks find their ticket in it
(`lib/fleet-store.sh` `fleet_store_worker_by_session`, which runs
`sqlite3 -readonly`). When control and workers are two Linux users, the
worker has no write access to the control directory. A reader of a
write-ahead store normally creates and maps the `-shm` side file, so "read
only" is not obviously enough.

How it is approximated with one user. A real fleetd store is written by a
separate process. Then the directory is set to mode 0555 and every file in
it to 0444. The owner of a file without the write bit cannot open it for
writing and cannot create a file in the directory, which is what the second
user would meet. The writer keeps the descriptors it already has, as fleetd
would keep its own access. root ignores these modes, so the test is skipped
as root.

This is a record of what happens, not a rule fleetd enforces. No code
follows from it here. What it shows (SQLite 3.22 or later):

    writer state             mode=ro     sqlite3 -readonly   the hook's lookup
    running                  reads       reads               finds the worker
    inside a write           reads the   reads the           finds the worker
                             last commit last commit
    stopped, not cleanly     reads       reads               finds the worker
    (side files left)
    stopped cleanly          refused     refused             finds nothing
    (no side files)

So a reader without write access works while fleetd runs, and stops working
once fleetd has closed the store cleanly: the reader would have to create
the side files. The Stop hook then falls back to the run record. `immutable=1`
reads a cleanly closed store but ignores the write-ahead file of a running
one, so it gives old or missing data while fleetd runs; it is not a way out.

Not shown: a real second user (other owner, group read only). That is the
two-user work of a later phase.
"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

FLEET_ROOT = Path(__file__).resolve().parent.parent.parent
LIB = FLEET_ROOT / 'lib'
SESSION = 'spike-session-1'
TID = 'SPK-1'

# The writer: a real store, one worker row, then commands on stdin.
WRITER = r'''
import sys
sys.path.insert(0, sys.argv[2])
from fleetd import store
st = store.open_store(sys.argv[1])
st.record_worker_spawn(sys.argv[3], 4242, generation=1,
                       session_id=sys.argv[4])
print('ready', flush=True)
for line in sys.stdin:
    cmd = line.strip()
    if cmd == 'begin':
        st.conn.execute('BEGIN IMMEDIATE')
        st.conn.execute(
            "INSERT INTO workers (tid, phase, pid, start_ticks, generation, "
            "session_id, reason, status, started_at) VALUES "
            "(?, '', 1, '', 2, 'uncommitted', '', 'running', '')",
            (sys.argv[3],))
    elif cmd == 'spawn':
        st.record_worker_spawn(sys.argv[3], 4243, generation=2,
                               session_id='second')
    elif cmd == 'close':
        st.close()
    elif cmd == 'quit':
        break
    print('ok', flush=True)
'''

READER = r'''
import sqlite3, sys
try:
    conn = sqlite3.connect(sys.argv[1], uri=True, timeout=1)
    print('rows', conn.execute('SELECT count(*) FROM workers').fetchone()[0])
except sqlite3.Error as exc:
    print('error', exc)
'''


@unittest.skipIf(os.geteuid() == 0,
                 'root ignores file modes: a read-only directory cannot be '
                 'made as root')
class StoreReadOnlySpike(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = Path(self._tmp.name).resolve() / 'control'
        self.dir.mkdir()
        self.addCleanup(self._unlock)
        self.db = self.dir / 'fleet-state.db'
        self.writer = subprocess.Popen(
            [sys.executable, '-c', WRITER, str(self.dir), str(FLEET_ROOT),
             TID, SESSION],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        self.addCleanup(self._stop_writer)
        self.assertEqual(self.writer.stdout.readline().strip(), 'ready')

    # ── helpers ──────────────────────────────────────────────────────────

    def _stop_writer(self):
        if self.writer.poll() is None:
            self.writer.kill()
        self.writer.wait()
        for stream in (self.writer.stdin, self.writer.stdout):
            try:
                stream.close()
            except OSError:
                pass

    def tell(self, command):
        self.writer.stdin.write(command + '\n')
        self.writer.stdin.flush()
        return self.writer.stdout.readline().strip()

    def lock(self):
        """No write access for a new opener: directory 0555, files 0444."""
        for path in self.dir.iterdir():
            os.chmod(path, 0o444)
        os.chmod(self.dir, 0o555)
        with self.assertRaises(OSError):
            (self.dir / 'probe').write_text('')
        with self.assertRaises(OSError):
            open(self.db, 'r+b')

    def _unlock(self):
        os.chmod(self.dir, 0o755)
        for path in self.dir.iterdir():
            os.chmod(path, 0o644)

    def names(self):
        return sorted(p.name for p in self.dir.iterdir())

    def read(self, query='mode=ro'):
        out = subprocess.run(
            [sys.executable, '-c', READER, f'file:{self.db}?{query}'],
            capture_output=True, text=True, timeout=30).stdout.split(None, 1)
        return (out[0], out[1].strip()) if len(out) == 2 else ('none', '')

    def cli(self):
        if not shutil.which('sqlite3'):
            return None
        run = subprocess.run(
            ['sqlite3', '-readonly', '-batch', str(self.db),
             'SELECT count(*) FROM workers;'],
            capture_output=True, text=True, timeout=30)
        return run.returncode, run.stdout.strip()

    def hook_lookup(self):
        """`fleet_store_worker_by_session`, as the Stop hooks call it."""
        if not shutil.which('sqlite3'):
            return None
        env = {k: v for k, v in os.environ.items()
               if not k.startswith('FLEET_')}
        env['FLEET_STATE_DIR'] = str(self.dir)
        run = subprocess.run(
            ['bash', '-c', 'source "$1"; fleet_store_worker_by_session '
             '"$2" "$3"', '_', str(LIB / 'fleet-store.sh'), SESSION,
             str(self.dir)],
            capture_output=True, text=True, timeout=30, env=env)
        return run.stdout.strip()

    def side_files(self):
        return [n for n in self.names() if n != 'fleet-state.db']

    # ── the four writer states ───────────────────────────────────────────

    def test_while_the_writer_runs(self):
        self.lock()
        self.assertEqual(self.side_files(),
                         ['fleet-state.db-shm', 'fleet-state.db-wal'])
        self.assertEqual(self.read(), ('rows', '1'))
        if self.cli() is not None:
            self.assertEqual(self.cli(), (0, '1'))
            self.assertEqual(self.hook_lookup(), f'{TID}|1')
        # The writer keeps its access and the reader sees the new commit.
        self.assertEqual(self.tell('spawn'), 'ok')
        self.assertEqual(self.read(), ('rows', '2'))
        # The reader made no file.
        self.assertEqual(self.side_files(),
                         ['fleet-state.db-shm', 'fleet-state.db-wal'])

    def test_inside_a_write(self):
        self.assertEqual(self.tell('begin'), 'ok')
        self.lock()
        # The last commit, not the open transaction, and no wait.
        self.assertEqual(self.read(), ('rows', '1'))
        if self.cli() is not None:
            self.assertEqual(self.cli(), (0, '1'))
            self.assertEqual(self.hook_lookup(), f'{TID}|1')

    def test_after_the_writer_was_killed(self):
        self.writer.kill()
        self.writer.wait()
        self.lock()
        self.assertEqual(self.side_files(),
                         ['fleet-state.db-shm', 'fleet-state.db-wal'])
        self.assertEqual(self.read(), ('rows', '1'))
        if self.cli() is not None:
            self.assertEqual(self.cli(), (0, '1'))
            self.assertEqual(self.hook_lookup(), f'{TID}|1')

    def test_after_a_clean_stop_the_store_cannot_be_read(self):
        self.assertEqual(self.tell('close'), 'ok')
        self.lock()
        # A clean close removes the side files; a reader would have to
        # make them again and cannot.
        self.assertEqual(self.side_files(), [])
        kind, _detail = self.read()
        self.assertEqual(kind, 'error')
        if self.cli() is not None:
            code, out = self.cli()
            self.assertNotEqual(code, 0)
            self.assertEqual(out, '')
            # The hook's lookup prints nothing; the hook then reads the
            # run record instead.
            self.assertEqual(self.hook_lookup(), '')
        self.assertEqual(self.side_files(), [])
        # immutable=1 reads the closed store.
        self.assertEqual(self.read('mode=ro&immutable=1'), ('rows', '1'))

    def test_immutable_does_not_see_a_running_writers_commits(self):
        # Not a way out: it skips the write-ahead file, where a running
        # fleetd's commits are.
        self.assertEqual(self.tell('spawn'), 'ok')
        self.lock()
        self.assertEqual(self.read(), ('rows', '2'))
        self.assertNotEqual(self.read('mode=ro&immutable=1'), ('rows', '2'))


if __name__ == '__main__':
    unittest.main()
