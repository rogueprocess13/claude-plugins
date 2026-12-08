"""Where every file lands over one whole worker cycle (control-state-split,
design D2 test 3).

One hermetic cycle with real processes, each step run by the principal that
runs it in a deployment:

    control   the start gate, a Supervisor, the instance lock, the spawn
              queue and one spawn (`_consume_queue`)
    worker    a real child of fleetd, started with the environment fleetd
              built for it. It writes its pipeline log, runs the pipeline's
              stop-file and background-ledger code (`spawn-helper.sh`),
              records a gate hold (`emit_event`), drains its outbox once
              (`outbox-drain.sh`) and runs the Stop hook (`stop-capture.sh`)
    control   the reap (exit record, ingest of the hook record), the gate
              hold intake (a store row, the notifier's mark), the stop files

After every step the test records which files are new. Then, with
`FLEET_CONTROL_STATE_DIR` set:

- every file under the control root matches a catalogue row
  (`state_files.tsv`) of a control zone, and none of them first appeared
  in the worker's step;
- every file under the exchange root is one of the three exchange kinds, in
  the ticket's own directory;
- every file under the log dir, the workspace state and the scratch
  directory matches a row of the worker zone;
- the state directory used before stays empty.

With the setting unset the same cycle puts every file where it was before:
one state directory, the long exchange names, the pidfile in the scratch
directory.

This shows the layout. It is not a protection: every process here is one
Linux user, so the worker could write the control root. The test shows that
no shipped code path does.

Exceptions, each named below and held to an exact list:

- the worker's output capture is in the control root. fleetd creates the
  file and hands the worker a descriptor; the content is the worker's
  (catalogue zone `worker`), the name and the directory are control's.
- the store's two write-ahead side files (`fleet-state.db-shm`, `-wal`)
  may first appear in the worker's step. The Stop hook finds its ticket by
  reading the store, and a reader of a write-ahead store creates the side
  files when no other process has it open. So a worker still needs write
  access to the directory of the store; the store read by hooks is open
  work for the two-user layout (`test_store_readonly_spike.py`).
- the board cursor is in the control root. The drain the worker runs does
  nothing in the split layout; the one projection of the worker's event is
  the pusher pass fleetd runs when it reaps the worker, so the cursor first
  appears in the reap step. The pusher is given the test fixture driver
  (it has no setting for a driver directory; the drain script has).
- the tracker is not called: the comment fleetd would post for a new hold is
  replaced, and the board driver is the test fixture driver.
"""
import fnmatch
import json
import os
import signal
import sys
import tempfile
import textwrap
import time
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import __main__ as main_mod  # noqa: E402
from fleetd import control_state as cs  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import worker_env  # noqa: E402
from fleetd import worker_file  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
FLEETD = REPO / 'fleet-controller' / 'fleetd'
PIPELINE = REPO / 'ticket-auto-pipeline'
CATALOGUE = FLEETD / 'state_files.tsv'
FIXTURE_DRIVERS = PIPELINE / 'lib' / 'tests' / 'fixtures' / 'board-drivers'
TID = 'LAY-1'
QUESTION = 'Which of the two settings should the plan use?'

CONTROL_ZONES = ('control', 'control-readable')
# Worker content in a file control creates and names (see the docstring).
CONTROL_ROOT_WORKER_CONTENT = ('output-capture',)
# Made by whichever process opens the store while no other has it open.
STORE_SIDE_FILES = ('fleet-state.db-shm', 'fleet-state.db-wal')
# The fixture board driver's own record, beside the outbox.
FIXTURE_FILES = (f'{TID}-board-dispatch-jsonl-audit.jsonl',)

# The worker. It waits for the test's go file, so every file it makes
# appears in its own step, then does what a worker's scripts do.
WORKER_SH = r'''#!/usr/bin/env bash
set -uo pipefail
while [ ! -e "$LAYOUT_PROBE/go" ]; do sleep 0.02; done
export TICKET_ID="$LAYOUT_TID"
LIB="$LAYOUT_PIPELINE/lib"
fail() { echo "worker: $1" >>"$LAYOUT_PROBE/worker-errors"; }

# 1. The pipeline log, in the resolved log dir.
source "$LIB/log-dir.sh"
LOGS=$(ticket_log_dir) || LOGS="$FLEET_STATE_DIR"
LOG="$LOGS/$TICKET_ID-pipeline.log"
{
  echo "2026-01-05T00:00:00Z|META|schema|info|1"
  echo "2026-01-05T00:00:01Z|APPRAISE|appraise|done|ok"
} >>"$LOG"

# 2. spawn-helper.sh: the stop files and the background ledger.
source "$LIB/spawn-helper.sh" || fail "spawn-helper.sh did not load"
for kind in pinger watchdog; do
  f=$(_worker_stop_file "$kind") && : >"$f" || fail "stop file $kind"
done
_worker_bg_record "$TICKET_ID" pinger "$$" || fail "bg record"

# 3. A gate hold: the event and the log lines the entry gate writes.
source "$LIB/events.sh" || fail "events.sh did not load"
emit_event "$TICKET_ID" gate-held '{"reason":"complex-ticket"}' \
  >/dev/null 2>>"$LAYOUT_PROBE/worker-errors" || fail "emit_event"
{
  echo "2026-01-05T00:00:02Z|GATE|gate|fail|held: complex ticket"
  echo "2026-01-05T00:00:03Z|META|outcome|info|held: gate"
} >>"$LOG"

# 4. One outbox drain.
bash "$LAYOUT_PIPELINE/skills/ticket-flow/outbox-drain.sh" "$TICKET_ID" \
  >/dev/null 2>>"$LAYOUT_PROBE/worker-errors" || fail "outbox drain"

# 5. The Stop hook, with the payload Claude Code gives it.
bash "$LAYOUT_PIPELINE/hooks/stop-capture.sh" \
    <"$LAYOUT_PROBE/hook-payload.json" \
    >/dev/null 2>>"$LAYOUT_PROBE/worker-errors" || fail "stop hook"

echo '{"result": "done"}'
: >"$LAYOUT_PROBE/worker-done"
'''


def catalogue():
    """[(kind, pattern, zone, today)] for every catalogue row."""
    rows = []
    for line in CATALOGUE.read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            fields = line.split('\t')
            rows.append((fields[0], fields[1], fields[2], fields[3]))
    return rows


def rows_for(name, rows):
    """The catalogue rows whose pattern matches a file name or a relative
    path."""
    return [r for r in rows if fnmatch.fnmatchcase(name, r[1])]


class _Cycle(unittest.TestCase):
    """One whole cycle. `split` says whether the control setting is set."""
    split = True

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        for name in ('state', 'logs', 'repos', 'home', 'probe'):
            (self.root / name).mkdir()
        (self.root / 'scratch').mkdir(mode=0o700)
        os.chmod(self.root / 'scratch', 0o700)
        (self.root / 'probe' / 'worker.sh').write_text(WORKER_SH)
        self.ctl, self.xch = self.root / 'ctl', self.root / 'xch'
        self.logs = self.root / 'logs'
        self.steps = []          # [(step name, principal, [new files])]
        self._seen = set()
        self._pids = []
        self.addCleanup(self._kill_leftovers)
        worker_env.reset_for_test()
        self.addCleanup(worker_env.reset_for_test)
        worker_file._reported.clear()

        env = {
            'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
            'HOME': str(self.root / 'home'),
            'LC_ALL': 'C.UTF-8',
            'REPOS_ROOT': str(self.root / 'repos'),
            'TICKET_TMP_DIR': str(self.root / 'scratch'),
            'FLEET_STATE_DIR': str(self.root / 'state'),
            'FLEET_BOARD_DRIVERS': 'jsonl-audit',
            'OUTBOX_DRAIN_DRIVER_DIR_OVERRIDE': str(FIXTURE_DRIVERS),
            'TICKET_LIB_SYNC_CHECK': 'off',
            'LAYOUT_PROBE': str(self.root / 'probe'),
            'LAYOUT_PIPELINE': str(PIPELINE),
            'LAYOUT_TID': TID,
        }
        if self.split:
            env[cs.CONTROL_SETTING] = str(self.ctl)
            env[cs.EXCHANGE_SETTING] = str(self.xch)
            env[cs.LOG_SETTING] = str(self.logs)
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        for name, value in (('FLEET_OBSERVER_ENABLE', False),
                            ('FLEET_PHASE_DISPATCH_ENABLE', False),
                            ('FLEET_STATE_DIR', str(self.root / 'state')),
                            ('DEFAULT_PIDFILE', None)):
            p = mock.patch.object(sup_mod, name, value)
            p.start()
            self.addCleanup(p.stop)
        # The tracker comment for a new hold is a network call.
        p = mock.patch.object(sup_mod._gate_hold_mod,
                              'post_gate_hold_comment', return_value=False)
        self.comment = p.start()
        self.addCleanup(p.stop)
        # fleetd's pusher finds drivers in the pipeline's own directory; the
        # fixture driver is not there.
        real = sup_mod._pusher_mod._driver_script
        p = mock.patch.object(
            sup_mod._pusher_mod, '_driver_script',
            lambda name, lib_dir=None, driver_dir_override=None: real(
                name, lib_dir=lib_dir,
                driver_dir_override=str(FIXTURE_DRIVERS)))
        p.start()
        self.addCleanup(p.stop)

    # ── helpers ──────────────────────────────────────────────────────────

    def _kill_leftovers(self):
        for pid in self._pids:
            for send in (os.killpg, os.kill):
                try:
                    send(pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
            try:
                os.waitpid(pid, 0)
            except ChildProcessError:
                pass

    def files(self):
        """Every file and link under the roots, as paths relative to the
        sandbox; the probe directory (the test's own) is left out."""
        found = set()
        for path in self.root.rglob('*'):
            rel = path.relative_to(self.root)
            if rel.parts[0] == 'probe':
                continue
            if path.is_symlink() or not path.is_dir():
                found.add(str(rel))
        return found

    def step(self, name, principal):
        now = self.files()
        self.steps.append((name, principal, sorted(now - self._seen)))
        self._seen = now

    def first_seen(self, rel):
        for name, principal, new in self.steps:
            if rel in new:
                return name, principal
        return None, None

    def under(self, directory):
        prefix = directory + '/'
        return sorted(f[len(prefix):] for f in self._seen
                      if f.startswith(prefix))

    def run_cycle(self):
        # Control: the start gate, the supervisor, the lock.
        state = main_mod.control_state_gate(str(self.root / 'state'))
        sup = sup_mod.Supervisor(state_dir=state, spawn_enabled=True,
                                 max_concurrent=1)
        self.sup = sup
        sup.acquire_lock()
        self.addCleanup(sup.release_lock)
        sup.ensure_log_dir_anchor()
        sup.worker_env_at_start()
        sup.scan_workers()
        self.step('start', 'control')

        # Control: one queue entry (a fleet script writes it), one spawn.
        queue = Path(state) / (
            f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        with open(queue, 'a') as handle:
            handle.write(json.dumps({
                'tid': TID, 'reason': 'dispatched', 'generation': 1,
                'timestamp': datetime.now(timezone.utc).isoformat(),
            }) + '\n')
        consumed = sup._consume_queue(cmd_override=[
            'bash', str(self.root / 'probe' / 'worker.sh')])
        self.assertEqual(consumed, {TID})
        child = sup._children.get(TID)
        self.assertIsNotNone(child)
        self._pids.append(child['pid'])
        self.step('spawn', 'control')

        # Worker: everything it does, in its own step. The hook payload
        # carries the session id fleetd recorded for this worker, as
        # Claude Code's own payload does.
        (self.root / 'probe' / 'hook-payload.json').write_text(json.dumps({
            'session_id': child.get('session_id') or '',
            'last_assistant_message': QUESTION}) + '\n')
        (self.root / 'probe' / 'go').write_text('')
        deadline = time.monotonic() + 60
        done = self.root / 'probe' / 'worker-done'
        while not done.exists() and time.monotonic() < deadline:
            time.sleep(0.05)
        errors = self.root / 'probe' / 'worker-errors'
        self.assertTrue(done.exists(), 'the worker did not finish: ' + (
            errors.read_text() if errors.exists() else 'no error file'))
        self.assertFalse(
            errors.exists() and 'worker:' in errors.read_text(),
            errors.read_text() if errors.exists() else '')
        self.step('worker', 'worker')

        # Control: the reap.
        deadline = time.monotonic() + 30
        while sup._children.get(TID) is not None and (
                time.monotonic() < deadline):
            sup._reap_children()
            time.sleep(0.05)
        self.assertIsNone(sup._children.get(TID), 'the worker was not reaped')
        self.step('reap', 'control')

        # Control: the hold becomes a store row and a notifier mark.
        sup._gate_hold_intake_pass()
        self.step('hold', 'control')

        # Control: the stop files of a kill.
        sup_mod._write_stop_files(TID, state)
        self.step('stop-files', 'control')
        return Path(state)


class SplitLayout(_Cycle):
    split = True

    def test_every_file_is_in_the_root_of_its_zone(self):
        state = self.run_cycle()
        rows = catalogue()
        self.assertEqual(state, self.ctl)

        # 1. The control root: control rows only, none made by the worker.
        control_files = self.under('ctl')
        self.assertTrue(control_files)
        for name in control_files:
            with self.subTest(root='control', file=name):
                matched = rows_for(name, rows)
                kinds = {r[0] for r in matched}
                zones = {r[2] for r in matched}
                self.assertTrue(matched, f'{name} is in no catalogue row')
                self.assertTrue(
                    zones & set(CONTROL_ZONES)
                    or kinds & set(CONTROL_ROOT_WORKER_CONTENT),
                    f'{name} is a {sorted(zones)} file in the control root')
                step, principal = self.first_seen(f'ctl/{name}')
                if name in STORE_SIDE_FILES:
                    continue
                self.assertEqual(
                    principal, 'control',
                    f'{name} first appeared in the step "{step}"')
        # What the cycle is known to leave there.
        for expected in ('fleetd.pid', 'fleet-state.db',
                         f'{TID}-gen1-exit.json',
                         f'{TID}-gen1-hook.accepted.json',
                         f'{TID}-gate-held-notify.json', f'{TID}-run.json',
                         f'{TID}-gen1.json'):
            self.assertIn(expected, control_files)
        # The output capture is the one worker-content file, made at spawn.
        captures = [n for n in control_files
                    if {r[0] for r in rows_for(n, rows)}
                    & set(CONTROL_ROOT_WORKER_CONTENT)
                    and not {r[2] for r in rows_for(n, rows)}
                    & set(CONTROL_ZONES)]
        self.assertEqual(captures, [f'{TID}-gen1.json', f'{TID}-gen1.stderr'])
        for name in captures:
            self.assertEqual(self.first_seen(f'ctl/{name}')[0], 'spawn')

        # 2. The exchange root: the ticket's directory, the short names.
        allowed = {
            cs.path('stop-file', state, tid=TID, stop_type='pinger').name,
            cs.path('stop-file', state, tid=TID, stop_type='watchdog').name,
            cs.path('bg-ledger', state, tid=TID).name,
            cs.path('hook-record', state, tid=TID, generation=1).name,
        }
        exchange_files = self.under('xch')
        self.assertTrue(exchange_files)
        for name in exchange_files:
            with self.subTest(root='exchange', file=name):
                parts = Path(name).parts
                self.assertEqual(len(parts), 2, name)
                self.assertEqual(parts[0], TID)
                self.assertIn(parts[1], allowed)
        # The worker made its stop files and ledger there; the hook record
        # was there after the worker's step and is gone after the ingest.
        worker_new = dict((s[0], s[2]) for s in self.steps)['worker']
        for short in ('pinger-stop', 'watchdog-stop', 'bgpids.txt',
                      'gen1-hook.json'):
            self.assertIn(f'xch/{TID}/{short}', worker_new)
        self.assertNotIn(f'{TID}/gen1-hook.json', exchange_files)
        accepted = json.loads(
            (self.ctl / f'{TID}-gen1-hook.accepted.json').read_text())
        self.assertEqual(accepted.get('last_assistant_message'), QUESTION)

        # 3. The log dir: worker rows only. No board cursor: the worker's
        # drain did nothing, and fleetd's pusher keeps the cursor in the
        # control root.
        log_files = self.under('logs')
        for expected in (f'{TID}-pipeline.log', f'{TID}-outbox.jsonl'):
            self.assertIn(expected, log_files)
        for name in log_files:
            with self.subTest(root='log', file=name):
                if name in FIXTURE_FILES:
                    continue
                matched = [r for r in rows_for(name, rows) if r[3] == 'log']
                self.assertTrue(matched, f'{name} is in no log-dir row')
                self.assertTrue(
                    {r[2] for r in matched} & {'worker'},
                    f'{name} is a control file in the log dir')
        self.assertEqual([n for n in log_files if '-cursor-' in n], [])
        for name in (f'.{TID}-cursor-jsonl-audit.json',
                     f'.{TID}-cursor-jsonl-audit.lock'):
            self.assertIn(name, control_files)
            self.assertEqual(self.first_seen(f'ctl/{name}'),
                             ('reap', 'control'))
        # The worker's one event was projected once, by the pusher pass of
        # the reap step, not by the worker.
        audit = f'logs/{FIXTURE_FILES[0]}'
        self.assertEqual(self.first_seen(audit), ('reap', 'control'))
        projected = [json.loads(line) for line in
                     (self.root / audit).read_text().splitlines()]
        self.assertEqual([r.get('event') for r in projected], ['gate-held'])
        self.assertEqual(
            json.loads((self.ctl / f'.{TID}-cursor-jsonl-audit.json')
                       .read_text()).get('seq'), projected[0].get('seq'))

        # 4. The scratch directory and the workspace state: worker rows,
        # and no pidfile.
        for name in self.under('scratch'):
            with self.subTest(root='scratch', file=name):
                matched = [r for r in rows_for(name, rows)
                           if r[3] == 'scratch']
                self.assertTrue(matched, f'{name} is in no scratch row')
                self.assertEqual({r[2] for r in matched}, {'worker'})
        for name in self.under('repos/.ticket-auto'):
            with self.subTest(root='repos', file=name):
                matched = [r for r in rows_for(name, rows)
                           if r[3] == 'repos']
                self.assertTrue(matched, f'{name} is in no workspace row')
                self.assertEqual({r[2] for r in matched}, {'worker'})

        # 5. Nothing anywhere else: not in the state directory used before,
        # not in the home directory.
        self.assertEqual(self.under('state'), [])
        self.assertEqual(self.under('home'), [])
        known = ('ctl/', 'xch/', 'logs/', 'scratch/', 'repos/.ticket-auto/')
        self.assertEqual([f for f in sorted(self._seen)
                          if not f.startswith(known)], [])

        # 6. The worker's step made nothing in the control root, and the
        # tracker comment was the only call replaced.
        self.assertEqual(
            [f for f in worker_new if f.startswith('ctl/')
             and f[len('ctl/'):] not in STORE_SIDE_FILES], [])
        self.assertEqual(self.comment.call_count, 1)

    def test_the_worker_was_given_the_three_directories(self):
        self.run_cycle()
        # The worker resolved every path from its own environment: had it
        # not been given the exchange and log settings, its files would be
        # in the control root and the first test would fail. Here: the
        # registry it read names the control root as the state directory.
        record = json.loads((self.ctl / f'{TID}-run.json').read_text())
        self.assertEqual(record.get('tid'), TID)
        self.assertTrue((self.logs / f'{TID}-pipeline.log').is_file())
        self.assertFalse((self.ctl / f'{TID}-pipeline.log').exists())


class TodaysLayout(_Cycle):
    split = False

    def test_the_same_cycle_puts_every_file_where_it_was(self):
        state = self.run_cycle()
        rows = catalogue()
        self.assertEqual(state, self.root / 'state')
        # No control or exchange directory exists.
        self.assertFalse(self.ctl.exists())
        self.assertFalse(self.xch.exists())
        state_files = self.under('state')
        for name in state_files:
            with self.subTest(file=name):
                if name in FIXTURE_FILES:
                    continue
                self.assertTrue(
                    [r for r in rows_for(name, rows)
                     if r[3] in ('state', 'log')],
                    f'{name} is in no catalogue row')
        # The long exchange names and the hook record's accepted form do
        # not exist: the record is read in place.
        for expected in (f'ticket-auto-{TID}-pinger-stop',
                         f'ticket-auto-{TID}-watchdog-stop',
                         f'ticket-auto-{TID}-bgpids.txt',
                         f'{TID}-gen1-hook.json', f'{TID}-gen1-exit.json',
                         f'{TID}-pipeline.log', f'{TID}-outbox.jsonl',
                         f'{TID}-gate-held-notify.json', 'fleet-state.db'):
            self.assertIn(expected, state_files)
        self.assertEqual(
            [n for n in state_files if n.endswith('.accepted.json')], [])
        self.assertEqual([n for n in state_files if '/' in n], [])
        # The pidfile is in the scratch directory.
        self.assertIn('fleetd.pid', self.under('scratch'))
        self.assertNotIn('fleetd.pid', state_files)
        self.assertEqual(self.under('logs'), [])
        self.assertEqual(self.under('home'), [])
        # The worker's own drain projected its event and wrote the cursor
        # beside the outbox, as before; fleetd's exit pass did nothing.
        for name in (f'.{TID}-cursor-jsonl-audit.json', FIXTURE_FILES[0]):
            self.assertEqual(self.first_seen(f'state/{name}'),
                             ('worker', 'worker'))


class Pidfile(unittest.TestCase):
    """The default pidfile is a control file: in the control root when the
    setting is set, and a fleetd that still holds the scratch pidfile (one
    started without the setting) keeps the new one from starting."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        for name in ('ctl', 'state'):
            (self.root / name).mkdir()
        (self.root / 'scratch').mkdir(mode=0o700)
        os.chmod(self.root / 'scratch', 0o700)
        env = {k: v for k, v in os.environ.items()
               if k not in (cs.CONTROL_SETTING, cs.EXCHANGE_SETTING,
                            cs.LOG_SETTING, 'TICKET_TMP_OWNER_UID',
                            'TICKET_TMP_GROUP_GID')}
        env.update({
            cs.CONTROL_SETTING: str(self.root / 'ctl'),
            cs.EXCHANGE_SETTING: str(self.root / 'xch'),
            cs.LOG_SETTING: str(self.root / 'logs'),
            'TICKET_TMP_DIR': str(self.root / 'scratch'),
        })
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        patcher = mock.patch.object(sup_mod, 'DEFAULT_PIDFILE', None)
        patcher.start()
        self.addCleanup(patcher.stop)

    def _supervisor(self, **kw):
        return sup_mod.Supervisor(state_dir=str(self.root / 'ctl'),
                                  spawn_enabled=False, **kw)

    def _hold(self, path):
        """Take the lock an older fleetd would hold on `path`."""
        import fcntl
        fd = os.open(path, os.O_CREAT | os.O_RDWR, 0o644)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd

    def test_the_default_is_in_the_control_root(self):
        with mock.patch.object(sup_mod._phase_mod, 'ticket_tmp_dir',
                               side_effect=AssertionError('not asked')):
            self.assertEqual(sup_mod._default_pidfile(self.root / 'state'),
                             self.root / 'ctl' / 'fleetd.pid')
            sup = self._supervisor()
        sup.acquire_lock()
        try:
            self.assertEqual(
                (self.root / 'ctl' / 'fleetd.pid').read_text().split()[0],
                str(os.getpid()))
            self.assertEqual(list((self.root / 'scratch').iterdir()), [])
        finally:
            sup.release_lock()

    def test_the_old_places_are_the_scratch_pidfiles_and_the_legacy_one(self):
        self.assertEqual(sup_mod._old_pidfiles(), [
            sup_mod.LEGACY_PIDFILE,
            str(self.root / 'scratch' / 'fleetd.pid'),
            f'/tmp/ticket-auto-{os.geteuid()}/fleetd.pid'])
        with mock.patch.dict(os.environ):
            del os.environ[cs.CONTROL_SETTING]
            self.assertEqual(sup_mod._old_pidfiles(),
                             [sup_mod.LEGACY_PIDFILE])

    def test_a_fleetd_holding_the_scratch_pidfile_blocks_the_start(self):
        import io
        from contextlib import redirect_stderr
        old = self.root / 'scratch' / 'fleetd.pid'
        fd = self._hold(old)
        sup = self._supervisor()
        err = io.StringIO()
        with redirect_stderr(err), self.assertRaises(SystemExit):
            sup.acquire_lock()
        self.assertIn(str(old), err.getvalue())
        # The lock was given back and nothing was written to either file.
        self.assertIsNone(sup._lock.hold_fd)
        self.assertEqual((self.root / 'ctl' / 'fleetd.pid').read_text(), '')
        self.assertEqual(old.read_text(), '')
        # Once the older fleetd is gone the file it left does not block.
        import fcntl
        fcntl.flock(fd, fcntl.LOCK_UN)
        sup = self._supervisor()
        sup.acquire_lock()
        sup.release_lock()

    def test_a_planted_old_pidfile_does_not_block(self):
        (self.root / 'real').write_text('1')
        (self.root / 'scratch' / 'fleetd.pid').symlink_to(self.root / 'real')
        sup = self._supervisor()
        sup.acquire_lock()
        sup.release_lock()
        self.assertEqual((self.root / 'real').read_text(), '1')

    def test_an_explicit_pidfile_still_wins_and_probes_nothing(self):
        self._hold(self.root / 'scratch' / 'fleetd.pid')
        explicit = self.root / 'state' / 'mine.pid'
        sup = self._supervisor(pidfile=str(explicit))
        sup.acquire_lock()
        try:
            self.assertTrue(explicit.read_text().startswith(str(os.getpid())))
            self.assertFalse((self.root / 'ctl' / 'fleetd.pid').exists())
        finally:
            sup.release_lock()

    def test_a_setting_that_cannot_be_used_reads_as_todays_place(self):
        with mock.patch.dict(os.environ, {cs.CONTROL_SETTING: 'relative'}):
            self.assertEqual(sup_mod._default_pidfile(self.root / 'state'),
                             self.root / 'scratch' / 'fleetd.pid')


if __name__ == '__main__':
    unittest.main()
