"""`bin/spawner-run` and the bash scripts that use it (two-user-split P2b):
the mode, the workers, liveness, signals and the job status, and the kill,
stop and liveness functions of fleet-controller's bash with two users, with
one, and with no deployment file.

The fake spawner's workers are the test's own user, so `kill` would reach
them. In the bash cases `kill` is a function that notes the call and fails,
as it does for a process of another user.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import assurance  # noqa: E402
from fleetd import spawn_backend as sb  # noqa: E402
from fleetd import spawner_backend as spb  # noqa: E402
from fleetd import spawner_client as client  # noqa: E402
from fleetd import spawner_run  # noqa: E402
from fleetd.tests._fake_spawner import FakeSpawner  # noqa: E402

PLUGIN = Path(__file__).resolve().parent.parent.parent
COMMAND = PLUGIN / 'bin' / 'spawner-run'
LIB = PLUGIN / 'lib'
SLEEP = 'exec sleep 300'
STUBBORN = 'trap "" INT TERM; while :; do sleep 0.1; done'

# What bin/spawner-run does, with the deployment file of the test.
DRIVER = """#!{python}
import os, sys
sys.path.insert(0, {plugin!r})
from fleetd import assurance, spawner_run
d = assurance.load({file!r}, owner_uid=os.getuid(), top={top!r})
with open({log!r}, 'a') as f:
    f.write(' '.join(sys.argv[1:]) + '\\n')
code = spawner_run.main(deployment=d, server_uid=os.getuid())
sys.stdout.flush()
sys.exit(code)
"""


class _Base(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix='fleetd-spr-')).resolve()
        self.addCleanup(shutil.rmtree, self.root, ignore_errors=True)
        os.chmod(self.root, 0o755)
        self.logs = self.root / 'logs'
        self.logs.mkdir()
        self.sp = FakeSpawner(self.root / 'sp', workspace=self.root)
        self.sp.__enter__()
        self.addCleanup(self.sp.__exit__)
        self.file = self.root / 'deployment.json'
        self.asked = self.root / 'asked'
        self.driver = self.root / 'spawner-run'
        self.driver.write_text(DRIVER.format(
            python=sys.executable, plugin=str(PLUGIN), file=str(self.file),
            top=str(self.root), log=str(self.asked)))
        self.driver.chmod(0o755)
        self.deployment()
        self.backend = spb.SpawnerBackend(
            self.sp.socket_path, self.sp.capture_dir, server_uid=os.getuid())

    def deployment(self, **over):
        data = {'version': 1, 'two_user': True, 'managed': False,
                'worker_uid': os.getuid() + 1, 'control_uid': os.getuid(),
                'spawner_socket': self.sp.socket_path, **over}
        self.file.write_text(json.dumps(data))
        os.chmod(self.file, 0o644)

    def start(self, script=SLEEP, ticket='T-1', gen=1):
        return self.backend.start(sb.LaunchSpec(
            sb.KIND_WORKER, ['/bin/sh', '-c', script], {}, cwd=str(self.root),
            capture=(f'{ticket}-gen{gen}.json', f'{ticket}-gen{gen}.stderr'),
            identity={'ticket': ticket, 'generation': gen}))

    def run_cmd(self, *args, fd3=None):
        """(exit code, stdout, stderr) of the driver."""
        got = subprocess.run(
            [str(self.driver), *args], capture_output=True, timeout=60,
            pass_fds=() if fd3 is None else (fd3,))
        return got.returncode, got.stdout, got.stderr

    def job(self, *args):
        """The same, and the status as a dict."""
        read, write = os.pipe()
        try:
            got = self.run_cmd('job', '--status-fd', str(write), *args,
                               fd3=write)
        finally:
            os.close(write)
        with os.fdopen(read) as pipe:
            text = pipe.read()
        return (*got, dict(
            line.split('=', 1) for line in text.splitlines()))

    def sh_job(self, script, *more):
        return self.job('--cwd', str(self.root), '--timeout', '20', *more,
                        '--', '/bin/sh', '-c', script)


class Mode(_Base):
    def test_the_files(self):
        for over, want in (({}, b'two_user=1\nmanaged=0\n'),
                           ({'managed': True}, b'two_user=1\nmanaged=1\n'),
                           ({'two_user': False}, b'two_user=0\nmanaged=0\n'),
                           ({'no_such_key': 1}, b'two_user=1\nmanaged=0\n')):
            with self.subTest(over=over):
                self.deployment(**over)
                self.assertEqual(self.run_cmd('mode'), (0, want, b''))
        self.file.unlink()
        self.assertEqual(self.run_cmd('mode'),
                         (0, b'two_user=0\nmanaged=0\n', b''))
        self.assertEqual(self.sp.log, [])  # answered from the file alone

    def test_the_command_takes_the_fixed_path(self):
        """No argument and no environment name leads to another file."""
        with mock.patch.object(assurance, 'load',
                               return_value=assurance.NO_FILE) as load, \
                mock.patch.object(sys, 'stdout'):
            self.assertEqual(spawner_run.main(['mode']), 0)
        load.assert_called_once_with()
        if os.path.lexists(assurance.DEPLOYMENT_FILE):
            self.skipTest('this machine has a deployment file')
        got = subprocess.run([str(COMMAND), 'mode'], capture_output=True)
        self.assertEqual((got.returncode, got.stdout),
                         (0, b'two_user=0\nmanaged=0\n'))

    def test_nothing_is_asked_without_a_trusted_two_user_file(self):
        for over, code in (({'two_user': False}, b'NOT_TWO_USER'),
                           ({'no_such_key': 1},
                            b'DEPLOYMENT_FILE_BAD (UNKNOWN_KEY)')):
            self.deployment(**over)
            for args in (['workers'], ['alive', 'h'], ['signal', 'h', 'INT']):
                self.assertEqual(self.run_cmd(*args),
                                 (125, b'', b'spawner-run: ' + code + b'\n'))
        self.assertEqual(self.sp.log, [])


class Workers(_Base):
    def test_workers_alive_signal(self):
        one = self.start(gen=3)
        two = self.start(ticket='T-2')
        done = self.start('exit 0', ticket='T-3')
        end = time.monotonic() + 15
        while self.backend.alive(done) and time.monotonic() < end:
            time.sleep(0.02)
        rows = [f'T-1 {one.handle_id} {one.pid} 3\n',
                f'T-2 {two.handle_id} {two.pid} 1\n']
        self.assertEqual(self.run_cmd('workers'),
                         (0, ''.join(rows).encode(), b''))
        self.assertEqual(self.run_cmd('workers', '--ticket', 'T-2'),
                         (0, rows[1].encode(), b''))
        self.assertEqual(self.run_cmd('workers', '--ticket', 'T-9'),
                         (0, b'', b''))
        self.assertEqual(self.run_cmd('alive', one.handle_id)[0], 0)
        self.assertEqual(self.run_cmd('alive', done.handle_id)[0], 3)
        self.assertEqual(self.run_cmd('alive', 'h-none')[0], 3)
        self.assertEqual(self.run_cmd('signal', done.handle_id, 'KILL')[0], 3)
        self.assertEqual(self.run_cmd('signal', 'h-none', 'KILL')[0], 3)
        self.assertEqual(self.run_cmd('signal', one.handle_id, 'TERM')[0], 0)
        while self.backend.alive(one) and time.monotonic() < end:
            time.sleep(0.02)
        self.assertEqual(self.run_cmd('alive', one.handle_id)[0], 3)

    def test_unknown_is_never_gone(self):
        handle = self.start().handle_id
        for peer, down in (('root', False), ('worker', False),
                           ('control', True)):
            self.sp.peer, self.sp.down = peer, down
            for args in (['workers'], ['alive', handle],
                         ['signal', handle, 'KILL']):
                code, out, err = self.run_cmd(*args)
                self.assertEqual((code, out), (125, b''))
                self.assertIn(b'SPAWNER_UNREACHABLE' if down
                              else b'PEER_REFUSED', err)

    def test_an_empty_word_names_nothing(self):
        self.start()
        for args in (['alive', ''], ['alive'], ['alive', 'a b'],
                     ['signal', '', 'KILL'], ['signal', 'h', 'HUP'],
                     ['workers', '--ticket', ''], ['no-such'], []):
            with self.subTest(args=args):
                self.assertEqual(self.run_cmd(*args)[:2], (125, b''))
        self.assertEqual(self.sp.log[1:], [])

    def test_a_handle_may_start_with_a_dash(self):
        self.assertEqual(self.run_cmd('alive', '-h')[0], 3)
        self.assertEqual(self.sp.log[-1], {'request': 'alive',
                                           'handle': '-h'})

    def test_a_crash_is_not_an_answer(self):
        with mock.patch.object(client, 'call', side_effect=KeyError), \
                mock.patch.object(sys, 'stderr'):
            self.assertEqual(spawner_run.main(
                ['alive', 'h'], assurance.load(
                    self.file, owner_uid=os.getuid(), top=self.root)), 125)


class NotStarted(_Base):
    def test_127_and_no_status_without_its_module(self):
        bin_dir = Path(tempfile.mkdtemp()) / 'bin'
        self.addCleanup(shutil.rmtree, bin_dir.parent)
        bin_dir.mkdir()
        tool = shutil.copy(
            Path(spawner_run.__file__).parent.parent / 'bin' / 'spawner-run',
            bin_dir)
        run = subprocess.run([sys.executable, '-I', tool, 'mode'],
                             capture_output=True, text=True)
        self.assertEqual((run.returncode, run.stdout), (127, ''))
        self.assertIn('not started (ModuleNotFoundError)', run.stderr)


class Job(_Base):
    def test_what_passes_through(self):
        with mock.patch.dict(os.environ, {'JOB_A': 'x y', 'JOB_B': 'no'}):
            code, out, err, status = self.sh_job(
                r'printf "a\000%s%s\377" "$JOB_A" "$JOB_B"; echo e >&2; pwd; '
                'cat',
                '--env', 'JOB_A', '--env', 'JOB_UNSET')
        self.assertEqual((code, out, err), (
            0, b'a\0x y\xff' + str(self.root).encode() + b'\n', b'e\n'))
        self.assertEqual(status, {
            'SPAWNER_ERROR': '', 'SPAWNER_DETAIL': '',
            'SPAWNER_EXIT_TYPE': 'exit', 'SPAWNER_EXIT_CODE': '0',
            'SPAWNER_TIMED_OUT': '0', 'SPAWNER_STDOUT_TRUNCATED': '0',
            'SPAWNER_STDERR_TRUNCATED': '0', 'SPAWNER_RESULT': 'exited',
            'SPAWNER_STATUS': 'end'})

    def test_the_jobs_own_code_is_never_taken_for_a_failure(self):
        for number in (1, 2, 3, 125, 126, 127, 255):
            code, _, err, status = self.sh_job(f'exit {number}')
            self.assertEqual(
                (code, err, status['SPAWNER_RESULT'],
                 status['SPAWNER_EXIT_CODE'], status['SPAWNER_ERROR']),
                (number, b'', 'exited', str(number), ''))
        code, _, _, status = self.sh_job('kill -TERM $$')
        self.assertEqual((code, status['SPAWNER_EXIT_TYPE'],
                          status['SPAWNER_EXIT_CODE']), (143, 'signal', '15'))

    def test_time_limit_and_cut_output(self):
        code, _, _, status = self.job(
            '--cwd', str(self.root), '--timeout', '1', '--', '/bin/sh', '-c',
            SLEEP)
        self.assertEqual((code, status['SPAWNER_TIMED_OUT'],
                          status['SPAWNER_RESULT']), (137, '1', 'timed-out'))
        code, out, _, status = self.sh_job('head -c 40000 /dev/zero')
        self.assertEqual((code, len(out), status['SPAWNER_STDOUT_TRUNCATED'],
                          status['SPAWNER_STDERR_TRUNCATED']),
                         (0, 32768, '1', '0'))

    def failed(self, got, result, error):
        code, out, err, status = got
        self.assertEqual((code, out), (125, b''))
        self.assertIn(error.encode(), err)
        self.assertEqual((status['SPAWNER_RESULT'], status['SPAWNER_ERROR'],
                          status['SPAWNER_STATUS']), (result, error, 'end'))

    def test_refusals_did_not_run(self):
        self.sp.allow = []
        self.failed(self.sh_job('exit 0'), 'not-run', 'EXECUTABLE_REFUSED')
        self.sp.allow = None
        self.sp.job_limit = 0
        self.failed(self.sh_job('exit 0'), 'not-run', 'LIMIT_REACHED')
        sent = len(self.sp.log)
        for name in ('GH_TOKEN', 'PATH', 'LD_PRELOAD', 'a b'):
            self.failed(self.sh_job('exit 0', '--env', name), 'not-run',
                        'ENV_REFUSED')
        for args in (
                ['--cwd', '/x', '--timeout', '9', '--', 'sh'],
                ['--cwd', 'x', '--timeout', '9', '--', '/bin/sh'],
                ['--cwd', '/x', '--timeout', '601', '--', '/bin/sh'],
                ['--cwd', '/x', '--timeout', '0', '--', '/bin/sh'],
                ['--cwd', '/x', '--timeout', '9']):
            self.failed(self.job(*args), 'not-run', 'USAGE')
        self.assertEqual(len(self.sp.log), sent)
        self.deployment(two_user=False)
        self.failed(self.sh_job('exit 0'), 'not-run', 'NOT_TWO_USER')

    def test_no_whole_reply_is_unknown(self):
        self.sp.down = True
        self.failed(self.sh_job('exit 0'), 'unknown', 'SPAWNER_UNREACHABLE')
        os.rename(self.sp.socket_path, self.sp.socket_path + '-')
        self.failed(self.sh_job('exit 0'), 'not-run', 'SPAWNER_UNREACHABLE')
        os.rename(self.sp.socket_path + '-', self.sp.socket_path)

    def status_of(self, reply, out=None):
        """The status when the spawner answers `reply`."""
        read, write = os.pipe()
        with mock.patch.object(client, 'call', **reply), \
                mock.patch.object(sys, 'stderr'):
            code = spawner_run.main(
                ['job', '--status-fd', str(write), '--cwd', '/x', '--timeout',
                 '9', '--', '/bin/sh'], assurance.load(
                     self.file, owner_uid=os.getuid(), top=self.root))
        os.close(write)
        with os.fdopen(read) as pipe:
            return code, pipe.read()

    def test_an_answer_of_no_use_is_unknown(self):
        good = {'exit_type': 'exit', 'exit_code': 0, 'timed_out': False,
                'stdout': '', 'stderr': '', 'stdout_truncated': False,
                'stderr_truncated': False}
        self.assertIn('RESULT=exited',
                      self.status_of({'return_value': good})[1])
        for over in ({'exit_code': 256}, {'exit_type': 'x'},
                     {'stdout': '%'}, {'stdout_truncated': 1},
                     {'exit_code': None}):
            code, text = self.status_of({'return_value': {**good, **over}})
            self.assertEqual(code, 125, over)
            self.assertIn('SPAWNER_RESULT=unknown\nSPAWNER_STATUS=end\n',
                          text)
        for error in (client.SpawnerError('INTERNAL'),):
            code, text = self.status_of({'side_effect': error})
            self.assertEqual(code, 125)
            self.assertIn('SPAWNER_RESULT=unknown\n', text)

    def test_a_detail_is_one_line(self):
        error = client.SpawnerError('EXECUTABLE_REFUSED',
                                    'x\nSPAWNER_RESULT=exited')
        text = self.status_of({'side_effect': error})[1]
        self.assertEqual(
            [line for line in text.splitlines()
             if line.startswith('SPAWNER_RESULT=')],
            ['SPAWNER_RESULT=not-run'])

    def test_output_that_cannot_be_written(self):
        read, write = os.pipe()
        with open('/dev/full', 'w') as full:
            got = subprocess.run(
                [str(self.driver), 'job', '--status-fd', str(write), '--cwd',
                 str(self.root), '--timeout', '9', '--', '/bin/sh', '-c',
                 'echo x; exit 4'], stdout=full, stderr=subprocess.PIPE,
                pass_fds=(write,), timeout=60)
        os.close(write)
        with os.fdopen(read) as pipe:
            text = pipe.read()
        self.assertEqual(got.returncode, 125)
        self.assertIn(b'OUTPUT_NOT_WRITTEN', got.stderr)
        self.assertIn('SPAWNER_ERROR=OUTPUT_NOT_WRITTEN\n', text)
        # Its own end is not lost with the output.
        self.assertIn('SPAWNER_EXIT_CODE=4\n', text)
        self.assertIn('SPAWNER_RESULT=output-lost\n', text)

    def test_the_status_descriptor_is_checked_first(self):
        for fd in ('0', '2', '9', 'x'):
            code, _, err = self.run_cmd(
                'job', '--status-fd', fd, '--cwd', '/x', '--timeout', '9',
                '--', '/bin/sh')
            self.assertEqual(code, 125)
            self.assertIn(b'USAGE', err)
        self.assertEqual(self.sp.log, [])


class Bash(_Base):
    """fleet-controller's scripts."""

    def setUp(self):
        super().setUp()
        self.killed = self.root / 'kill-calls'
        self.logfile = self.log_of('T-1')

    def log_of(self, tid):
        path = self.logs / f'{tid}-pipeline.log'
        path.write_text('2026-01-01T00:00:00Z|META|schema|info|1\n')
        return path

    def run_record(self, tid, pid, name=None,
                   reason='planned-dispatch from INIT-42'):
        (self.logs / (name or f'{tid}-run.json')).write_text(json.dumps({
            'tid': tid, 'pid': str(pid), 'generation': 2, 'reason': reason,
            'started_at': '2026-01-01T00:00:00Z'}))

    def bash(self, text, file=None, command=None, **env):
        """Run `text` with both libraries loaded. `kill` is another
        user's: noted, and refused."""
        head = (
            f'source "{LIB}/fleet-dispatch.sh"\n'
            f'source "{LIB}/fleet-intervene.sh"\n'
            '_flow_mutex_held() { return 1; }\n'
            '_fleet_postmortem() { :; }\n'
            '_fleet_emit_ticket_killed() { echo "event gen=$3"; }\n'
            '_fleet_tid_live() { return 1; }\n'
            'get_parent_with_children() { echo '
            '\'{"parent":{"id":"e"},"children":[]}\'; }\n'
            f'_FLEET_DEPLOYMENT_FILE="{file or self.file}"\n'
            f'_FLEET_SPAWNER_RUN="{command or self.driver}"\n'
            f'kill() {{ echo "$*" >>"{self.killed}"; return 1; }}\n')
        return subprocess.run(
            ['bash', '-c', head + text], capture_output=True, text=True,
            timeout=90, cwd=self.root, env={
                'PATH': os.environ['PATH'], 'HOME': str(self.root),
                'FLEET_STATE_DIR': str(self.logs),
                'FLEET_PIPELINE_LOG_DIR': str(self.logs),
                'FLEET_KILL_GRACE_SECS': '1', **env})

    def kill_t1(self, **kw):
        got = self.bash(f'fleet_kill_pipeline T-1 test "{self.logs}"; '
                        'echo "rc=$?"', **kw)
        return got.stdout + got.stderr

    def signals(self):
        return [r['signal'] for r in self.sp.log if r['request'] == 'signal']

    def fence(self):
        path = self.logs / 'T-1-fence.json'
        if not path.exists():
            found = list(self.logs.glob('*T-1*fence*'))
            path = found[0] if found else path
        return json.loads(path.read_text())['fenced_generation'] \
            if path.exists() else None

    def test_mode(self):
        ask = 'if fleet_two_user; then echo two; else echo one; fi'
        self.assertEqual(self.bash(ask).stdout, 'two\n')
        self.assertEqual(self.bash(ask + ';' + ask).stdout, 'two\ntwo\n')
        self.assertEqual(self.asked.read_text(), 'mode\n' * 2)  # once each
        self.asked.unlink()
        self.deployment(two_user=False)
        self.assertEqual(self.bash(ask).stdout, 'one\n')
        self.deployment(no_such_key=1)
        self.assertEqual(self.bash(ask).stdout, 'two\n')
        # A command that cannot run, and one that says nothing.
        for command in ('/nowhere/spawner-run', '/bin/true', '/bin/false'):
            self.assertEqual(self.bash(ask, command=command).stdout, 'two\n')
        # A link to nothing is there (assurance.py calls it bad).
        link = self.root / 'link.json'
        link.symlink_to('/nowhere')
        self.asked.unlink()
        self.assertEqual(
            self.bash(ask, file=link, command='/bin/false').stdout, 'two\n')
        # No file: one user, and nothing is started. The environment
        # changes neither name.
        self.assertEqual(self.bash(ask, file='/nowhere/x').stdout, 'one\n')
        self.assertFalse(self.asked.exists())
        got = subprocess.run(
            ['bash', '-c', f'source "{LIB}/fleet-config.sh"; echo '
             '"$_FLEET_DEPLOYMENT_FILE|$_FLEET_SPAWNER_RUN|$_FLEET_TWO_USER|'
             '$_FLEET_WORKERS"'], capture_output=True, text=True, env={
                'PATH': os.environ['PATH'], '_FLEET_DEPLOYMENT_FILE': '/x',
                '_FLEET_SPAWNER_RUN': '/x', '_FLEET_TWO_USER': '0',
                '_FLEET_WORKERS': '|'})
        self.assertEqual(
            got.stdout, f'{assurance.DEPLOYMENT_FILE}|{COMMAND}||\n')

    def test_kill_ends_the_worker_by_handle(self):
        """Phase workers have no `T-1-run.json`: the spawner names them."""
        worker = self.start(gen=4)
        other = self.start(ticket='T-2')
        out = self.kill_t1(FLEET_KILL_GRACE_SECS='4')
        self.assertIn('killed T-1 (SIGINT)', out)
        self.assertIn('rc=0', out)
        self.assertIn('event gen=4', out)
        self.assertFalse(self.backend.alive(worker))
        self.assertTrue(self.backend.alive(other))
        self.assertEqual(self.signals(), ['INT'])
        self.assertIn('|META|outcome|info|stopped: fleet-kill (SIGINT); test',
                      self.logfile.read_text())
        self.assertEqual(self.fence(), 4)
        self.assertFalse(self.killed.exists())

    def test_kill_goes_up_the_rungs(self):
        worker = self.start(STUBBORN)
        self.assertIn('killed T-1 (SIGKILL)', self.kill_t1())
        self.assertEqual(self.signals(), ['INT', 'TERM', 'KILL'])
        self.assertFalse(self.backend.alive(worker))
        self.assertFalse(self.killed.exists())

    def test_a_worker_that_stops_by_itself(self):
        # It ends on the stop file, so however slow the script starts.
        stop = self.bash(f'_fleet_stop_file T-1 pinger "{self.logs}"').stdout
        self.assertIn(str(self.logs), stop)
        self.start(f'until [ -e "{stop.strip()}" ]; do sleep 0.05; done')
        self.assertIn('killed T-1 (cooperative)',
                      self.kill_t1(FLEET_KILL_GRACE_SECS='5'))
        self.assertEqual(self.signals(), [])
        self.assertEqual(self.fence(), 1)

    def test_no_running_worker(self):
        self.run_record('T-1', os.getpid())
        out = self.kill_t1()
        self.assertIn('killed T-1 (no running worker)', out)
        self.assertIsNone(self.fence())
        self.assertFalse(self.killed.exists())

    def test_a_kill_that_cannot_be_checked_is_never_reported_as_done(self):
        """The defect this slice ends: `kill -0` on another user's process
        fails, which read as dead."""
        worker = self.start()
        self.run_record('T-1', worker.pid)
        for setup in ('down', 'deaf', 'command', 'file'):
            with self.subTest(setup=setup):
                self.log_of('T-1')
                self.deployment()
                self.sp.down = setup == 'down'
                self.sp.deaf = 9 if setup == 'deaf' else 0
                if setup == 'file':
                    self.deployment(no_such_key=1)
                out = self.kill_t1(command='/bin/false'
                                   if setup == 'command' else None)
                self.assertIn('kill-unverified', out)
                self.assertIn('rc=3', out)
                self.assertNotIn('|outcome|', self.logfile.read_text())
                self.assertIn('|META|kill-unverified|warn|',
                              self.logfile.read_text())
                self.assertIsNone(self.fence())
                self.sp.down = False
                self.assertTrue(self.backend.alive(worker))
        self.assertFalse(self.killed.exists())

    def test_no_restart_beside_a_worker_that_may_run(self):
        self.start()
        restart = f'fleet_restart_pipeline T-1 test "{self.logs}"; echo "rc=$?"'
        self.sp.down = True
        got = self.bash(restart, FLEET_AUTO_RESTART='true')
        self.assertIn('rc=3', got.stdout)
        self.assertIn('not restarted', got.stderr)
        self.assertNotIn('fleet-restart', self.logfile.read_text())
        self.sp.down = False
        self.assertIn('rc=0', self.bash(
            restart, FLEET_AUTO_RESTART='true').stdout)
        self.assertIn('|META|fleet-restart-marker|', self.logfile.read_text())

    def test_the_reason_of_no_answer_is_told(self):
        for command, why in ((None, 'SPAWNER_UNREACHABLE'),
                             ('/nowhere/spawner-run', 'No such file')):
            self.sp.down = command is None
            got = self.bash('fleet_workers_snapshot', command=command)
            self.assertEqual(got.stdout, 'unknown\n')
            self.assertIn(why, got.stderr)
            self.assertIn('every ticket counts as running', got.stderr)
        self.sp.down = False

    def test_dry_run_signals_nothing(self):
        self.start()
        out = self.kill_t1(FLEET_DRY_RUN='true')
        self.assertIn('through the spawner', out)
        self.assertEqual(self.signals(), [])

    def test_the_active_count_asks_once(self):
        self.start()
        self.start(ticket='T-2')
        for tid in ('T-2', 'T-3', 'T-4'):
            self.log_of(tid)
        # A record of a live process says nothing here.
        self.run_record('T-3', os.getpid())
        count = f'_active_pipeline_count "{self.logs}"'
        self.assertEqual(self.bash(count).stdout, '2\n')
        self.assertEqual(self.asked.read_text(), 'mode\nworkers\n')
        # No answer: every ticket counts as running, so nothing is started.
        self.sp.down = True
        self.assertEqual(self.bash(count).stdout, '4\n')
        self.assertFalse(self.killed.exists())

    def alive(self, tid, **kw):
        return self.bash(f'if _registry_pid_alive {tid} "{self.logs}"; then '
                         'echo yes; else echo no; fi', **kw).stdout

    def test_registry_liveness(self):
        self.start()
        self.assertEqual(self.alive('T-1'), 'yes\n')
        self.assertEqual(self.alive('T-11'), 'no\n')
        self.assertEqual(self.alive('T'), 'no\n')
        self.sp.down = True
        self.assertEqual(self.alive('T-11'), 'yes\n')
        self.sp.down = False

    def stop(self, **kw):
        out = self.bash(
            f'fleet_stop_initiative INIT-42 test "{self.logs}" 2>&1',
            **kw).stdout
        return out, [line for line in out.splitlines()
                     if line.startswith('STOP_RESULT')]

    def test_stop_of_an_epic(self):
        one, two = self.start(), self.start(STUBBORN, ticket='T-2')
        self.log_of('T-2')
        self.log_of('T-3')
        self.run_record('T-1', one.pid, 'T-1-implement-run.json')
        self.run_record('T-2', two.pid)
        self.run_record('T-3', os.getpid())  # its worker is long gone
        out, [result] = self.stop()
        self.assertIn('killed=["T-1","T-2"]', result, out)
        # Every ticket of the epic is pinned, the killed ones too.
        self.assertIn('pinned=["T-1","T-2","T-3"]', result)
        self.assertFalse(self.backend.alive(one))
        self.assertFalse(self.backend.alive(two))
        self.assertFalse(self.killed.exists())

    def test_stop_pins_a_worker_it_cannot_ask_about(self):
        worker = self.start()
        self.run_record('T-1', worker.pid)
        self.sp.down = True
        out, [result] = self.stop()
        self.sp.down = False
        self.assertIn('killed=[]', result, out)
        self.assertIn('pinned=["T-1"]', result)
        self.assertIn('kill refused for T-1', out)
        self.assertTrue(self.backend.alive(worker))

    def test_one_user_goes_by_pid_as_before(self):
        """No file, and a file that says one user: `kill` by pid, and the
        spawner is never asked."""
        for file in ('/nowhere/deployment.json', self.file):
            with self.subTest(file=file):
                self.deployment(two_user=False)
                self.killed.unlink(missing_ok=True)
                self.log_of('T-1')
                self.run_record('T-1', 4000000)
                self.assertIn('(cooperative exit)', self.kill_t1(file=file))
                self.assertEqual(self.killed.read_text(), '-0 4000000\n')
                self.killed.unlink()
                self.assertEqual(self.alive('T-1', file=file), 'no\n')
                self.assertEqual(self.killed.read_text(), '-0 4000000\n')
                self.killed.unlink()
                self.stop(file=file)
                self.assertEqual(self.killed.read_text(), '-0 4000000\n')
        self.assertEqual(self.sp.log, [])
        self.assertEqual(set(self.asked.read_text().split('\n')),
                         {'mode', ''})


if __name__ == '__main__':
    unittest.main()
