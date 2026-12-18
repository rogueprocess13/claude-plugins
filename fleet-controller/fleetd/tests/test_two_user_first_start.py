"""No first start without a person with two users (two-user-split P9).

A pipeline log, an outbox and a manifest are a worker's files. What may queue
a ticket on their word (FLEET_AUTO_DISPATCH, the start-up reconcile,
FLEET_AUTO_RESUME_STALLED, the monitor's restart) does so only for a ticket
control's own record says was started before; auto-dispatch is refused. With
no deployment file every path does what it did.
"""

import json
import os
import sqlite3
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import pusher as pusher_mod  # noqa: E402
from fleetd import store as store_mod  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import test_spawner_run as spr  # noqa: E402
from fleetd.tests import test_spawner_supervisor as sps  # noqa: E402

LIB = spr.LIB
NOW = '2026-01-01T00:00:00Z'
CRASHED = f'{NOW}|META|schema|info|1\n{NOW}|IMPLEMENT|implement|start|go\n'
NEVER = 'fleet_reconcile: T-1 — never started by fleetd, left alone'
NO_ANSWER = "fleet_reconcile: T-1 — no answer from fleetd's own record"
MANIFESTS = '''
fleet_local_epics() { echo EP-1; }
get_epic_manifest_field() { echo '["T-1"]'; }
ticket_manifest_exists() { return 0; }
ensure_ticket_readiness() { return 0; }
get_ticket_manifest_field() {
  case "$2" in approved) echo true ;; stage) echo Ready ;; *) echo false ;; esac
}
fleet_dispatch_initiative() { echo "DISPATCHED $1" >>"$DISPATCHED"; }
'''


def store(state, workers=(), tickets=()):
    """fleetd's store, by its own module."""
    st = store_mod.open_store(str(state))
    for tid in tickets:
        st._ensure_ticket(tid)
    for tid in workers:
        st.record_worker_exit(st.record_worker_spawn(tid, 4000000, 1), 1)
    st.conn.commit()
    st.close()


class Bash(spr._Base):
    """The bash paths, control's directory beside the log directory."""

    def setUp(self):
        super().setUp()
        self.control = self.root / 'control'
        self.control.mkdir(mode=0o700)
        store(self.control)
        self.queue = self.control / 'fleet-default-spawn-queue.jsonl'
        self.dispatched = self.root / 'dispatched'

    def bash(self, text, two=True, lib='fleet-monitor.sh', **env):
        file = self.file if two else '/nowhere/deployment.json'
        head = (f'source "{LIB}/{lib}"\n'
                f'source "{LIB}/fleet-dispatch.sh"\n'
                '_flow_mutex_held() { return 1; }\n'
                '_fleet_tid_live() { return 1; }\n'
                f'_FLEET_DEPLOYMENT_FILE="{file}"\n'
                f'_FLEET_SPAWNER_RUN="{self.driver}"\n')
        env = {'PATH': os.environ['PATH'], 'HOME': str(self.root),
               'FLEET_CONTROL_STATE_DIR': str(self.control),
               'FLEET_WORKER_EXCHANGE_DIR': str(self.root / 'exchange'),
               'FLEET_PIPELINE_LOG_DIR': str(self.logs),
               'FLEET_AUTO_RESTART': 'true', 'DISPATCHED': str(self.dispatched),
               **env}
        got = subprocess.run(
            ['bash', '-c', head + text], capture_output=True, text=True,
            timeout=90, cwd=self.root,
            env={k: v for k, v in env.items() if v is not None})
        return got.stdout + got.stderr

    def log(self, tid='T-1', text=CRASHED):
        (self.logs / f'{tid}-pipeline.log').write_text(text)

    def queued(self):
        if not self.queue.exists():
            return []
        return [json.loads(x)['tid']
                for x in self.queue.read_text().splitlines()]

    def reconcile(self, **kw):
        return self.bash(f'fleet_reconcile_orphans "{self.logs}" '
                         f'"{self.queue}"', **kw)

    def record(self, name='T-1-last-generation', text='1'):
        (self.control / name).write_text(text)

    # ── the record ──────────────────────────────────────────────────────────

    def started(self, tid='T-1', **kw):
        out = self.bash(f'rc=0; fleet_started_before "{tid}" || rc=$?; '
                        'echo "rc=$rc"', **kw)
        return out.strip().split('rc=')[-1]

    def test_only_controls_own_record_counts(self):
        store(self.control, tickets=['T-1'])   # fleetd watched it
        self.log()                             # a worker wrote these
        for name in ('T-1-run.json', 'T-1-fence', 'T-1-last-generation',
                     'T-1-outbox.jsonl', 'T-1-gen1-exit.json'):
            (self.logs / name).write_text('{}')
        self.assertEqual(self.started(), '1')
        for name in ('T-1-run.json', 'T-1-implement-run.json', 'T-1-fence',
                     'T-1-last-generation', 'T-1-gen3-exit.json'):
            with self.subTest(name=name):
                self.record(name)
                self.assertEqual(self.started(), '0')
                self.assertEqual(self.started('T-11'), '1')
                (self.control / name).unlink()
        store(self.control, workers=['T-1'])
        self.assertEqual(self.started(), '0')
        self.assertEqual(self.started('T-11'), '1')

    def test_a_name_that_is_no_ticket_id_borrows_no_record(self):
        self.record('T-1-implement-run.json')
        self.record('T-1-run.json')
        for tid in ('T', 'T-1-implement', 'T-1*', '*', 'T-1/..', ''):
            with self.subTest(tid=tid):
                self.assertEqual(self.started(tid), '1')

    def test_no_answer_is_neither(self):
        db = self.control / 'fleet-state.db'
        good = db.read_bytes()
        self.assertEqual(self.started(FLEET_CONTROL_STATE_DIR=None), '2')
        db.write_bytes(b'x' * 4096)
        self.assertEqual(self.started(), '2')
        self.record()                # a file of control still says yes
        self.assertEqual(self.started(), '0')
        (self.control / 'T-1-last-generation').unlink()
        for extra in self.control.glob('fleet-state.db*'):
            extra.unlink()
        self.assertEqual(self.started(), '2')
        # The store is off: the files speak alone.
        self.assertEqual(self.started(FLEET_STORE_ENABLE='false'), '1')
        db.write_bytes(good)
        lock = sqlite3.connect(db, isolation_level=None)
        self.addCleanup(lock.close)
        lock.execute('PRAGMA journal_mode=DELETE')
        lock.execute('BEGIN EXCLUSIVE')
        self.assertEqual(self.started(), '2')

    # ── the start-up and the scoped reconcile ───────────────────────────────

    def test_a_planted_log_queues_nothing(self):
        self.log()
        out = self.reconcile()
        self.assertEqual(out.count(NEVER), 1, out)
        self.assertEqual(self.queued(), [])
        self.assertEqual((self.logs / 'T-1-pipeline.log').read_text(),
                         CRASHED)

    def test_a_planted_log_at_the_cap_is_not_dead_lettered(self):
        self.log(text=CRASHED + f'{NOW}|META|fleet-restart|info|restart x\n'
                 f'{NOW}|IMPLEMENT|implement|start|go\n' * 3)
        self.assertIn(NEVER, self.reconcile())
        self.assertEqual(list(self.control.glob('*dead-letter*')), [])

    def test_a_ticket_fleetd_started_is_queued(self):
        self.log()
        self.log('T-2')
        store(self.control, workers=['T-1'])
        out = self.reconcile()
        self.assertEqual(self.queued(), ['T-1'], out)
        self.assertIn('fleet-restart',
                      (self.logs / 'T-1-pipeline.log').read_text())

    def test_no_answer_leaves_the_ticket_this_time(self):
        self.log()
        (self.control / 'fleet-state.db').write_bytes(b'x' * 4096)
        out = self.reconcile()
        self.assertIn(NO_ANSWER, out)
        self.assertEqual(
            sup_mod._RECONCILE_NO_ANSWER_RE.findall(out), ['T-1'])
        self.assertEqual(self.queued(), [])

    def test_a_persons_dispatch_needs_no_record(self):
        self.log()
        self.reconcile(FLEET_RECONCILE_EPIC='EP-1', FLEET_RECONCILE_TIDS='T-1')
        self.assertEqual(self.queued(), ['T-1'])

    def test_one_user_reconciles_as_before(self):
        self.log()
        self.reconcile(two=False)
        self.assertEqual(self.queued(), ['T-1'])

    # ── auto-dispatch ───────────────────────────────────────────────────────

    def scan(self, name, **kw):
        out = self.bash(f'{MANIFESTS}{name} "{self.logs}"', **kw)
        line = next(x for x in out.splitlines() if x.startswith('{'))
        return json.loads(line), out

    def test_auto_dispatch_is_refused(self):
        for dry in ('false', 'true'):
            with self.subTest(dry=dry):
                found, out = self.scan(
                    '_fleet_scan_initiative_dispatch',
                    FLEET_AUTO_DISPATCH='true', FLEET_DRY_RUN=dry)
                self.assertEqual(found['severity'], 1)
                self.assertIn('1 undispatched: EP-1(1)', found['findings'])
                self.assertIn('is refused with two users: a person dispatches',
                              found['findings'])
                self.assertEqual(out.count('nothing was dispatched'), 1)
                self.assertNotIn('would dispatch', out)
        self.assertFalse(self.dispatched.exists())
        found, out = self.scan('_fleet_scan_initiative_dispatch')
        self.assertNotIn('refused', out)       # the flag is off: no word

    def test_one_user_auto_dispatch_as_before(self):
        found, out = self.scan('_fleet_scan_initiative_dispatch', two=False,
                               FLEET_AUTO_DISPATCH='true')
        self.assertEqual(found['findings'], '1 undispatched: EP-1(1)')
        self.assertEqual(self.dispatched.read_text(), 'DISPATCHED EP-1\n')

    # ── stalled approved children ───────────────────────────────────────────

    def stalled(self, **kw):
        return self.scan('_fleet_scan_stalled_approved_children',
                         FLEET_AUTO_RESUME_STALLED='true', **kw)[0]['findings']

    def test_stalled_child_never_started(self):
        said = self.stalled()
        self.assertIn('1 stalled approved child(ren): T-1 — not resumed, '
                      'never started by fleetd', said)
        self.assertNotIn('auto-resumed', said)
        self.assertEqual(self.queued(), [])

    def test_stalled_child_no_answer_then_started(self):
        db = self.control / 'fleet-state.db'
        good = db.read_bytes()
        db.write_bytes(b'x' * 4096)
        self.assertIn('not resumed this scan, no answer', self.stalled())
        self.assertEqual(self.queued(), [])
        db.write_bytes(good)
        store(self.control, workers=['T-1'])
        self.assertIn('auto-resumed: T-1', self.stalled())
        self.assertEqual(self.queued(), ['T-1'])

    def test_one_user_stalled_child_as_before(self):
        self.assertEqual(self.stalled(two=False),
                         '1 stalled approved child(ren): T-1 — '
                         'auto-resumed: T-1')
        self.assertEqual(self.queued(), ['T-1'])

    # ── the monitor's restart ───────────────────────────────────────────────

    def monitor(self, **kw):
        self.log()
        return self.bash(
            'fleet_detect_all() { echo \'{"summary":{"total":1,"ok":0,'
            '"warn":0,"kill":0,"restart":1},"pipelines":[{"tid":"T-1",'
            '"severity":3,"anomalies":"abandoned"}],"fleet_wide":{}}\'; }\n'
            'fleet_kill_pipeline() { return 0; }\n'
            'fl_write() { echo "fl|$*"; }\nworktree_gc() { :; }\n'
            f'fleet_monitor_cycle "{self.logs}"', **kw)

    def test_monitor_restart(self):
        self.assertIn('not restarted: T-1 was never started', self.monitor())
        self.assertEqual(self.queued(), [])
        db = self.control / 'fleet-state.db'
        good = db.read_bytes()
        db.write_bytes(b'x' * 4096)
        self.assertIn('not restarted this cycle', self.monitor())
        self.assertEqual(self.queued(), [])
        db.write_bytes(good)
        self.record()
        out = self.monitor()
        self.assertEqual(self.queued(), ['T-1'], out)

    def test_one_user_monitor_as_before(self):
        out = self.monitor(two=False)
        self.assertEqual(self.queued(), ['T-1'], out)


    # ── the folder of the logs ──────────────────────────────────────────────

    def from_fleetd(self, **kw):
        """As fleetd calls it: its own directory, which holds no log."""
        return self.bash(f'fleet_reconcile_orphans "{self.control}" '
                         f'"{self.queue}"', **kw)

    def test_the_logs_are_scanned_and_the_records_stay_with_control(self):
        """A crashed ticket with a record is queued once per crash, the marker
        is in the real log, and the cap ends it in control's dead letters."""
        self.log()
        self.record(text='4')
        real = self.logs / 'T-1-pipeline.log'
        self.assertIn('  resumed T-1', self.from_fleetd())
        self.assertNotIn('resumed', self.from_fleetd())   # still queued
        self.assertEqual(self.queued(), ['T-1'])
        self.assertEqual(
            json.loads(self.queue.read_text())['generation'], 5)
        self.assertEqual(real.read_text().count('|fleet-restart|'), 1)
        with real.open('a') as f:
            f.write(f'{NOW}|IMPLEMENT|implement|start|go\n')
        self.queue.unlink()
        self.from_fleetd(FLEET_MAX_RESTARTS='2')
        self.assertEqual(self.queued(), ['T-1'])
        self.assertEqual(real.read_text().count('|fleet-restart|'), 2)
        self.queue.unlink()
        out = self.from_fleetd(FLEET_MAX_RESTARTS='2')
        self.assertIn('restart cap reached (2/2), dead-lettered', out)
        self.assertEqual(self.queued(), [])
        self.assertIn('|META|dead-letter|warn|', real.read_text())
        self.assertEqual(
            [p.name for p in self.root.rglob('*dead-letter.jsonl')],
            ['fleet-default-spawn-queue-dead-letter.jsonl'])
        self.assertTrue(list(self.control.glob('*dead-letter.jsonl')))
        self.assertEqual(list(self.control.glob('*-pipeline.log')), [])
        self.from_fleetd()                     # and it stays ended
        self.assertEqual(self.queued(), [])

    def test_unset_auto_restart_is_off_with_two_users(self):
        self.log()
        self.record()
        for said in (None, '', 'false'):
            self.assertIn('auto-restart disabled',
                          self.from_fleetd(FLEET_AUTO_RESTART=said))
        ask = 'unset FLEET_AUTO_RESTART; fleet_can_restart T-1 && echo yes'
        self.assertNotIn('yes', self.bash(ask))
        self.assertIn('yes', self.bash(ask, two=False))
        self.assertEqual(self.queued(), [])

    # ── a person's dispatch and the auto-restart switch (fleet 0.139.8) ────

    def by_person(self, mark='person', epic='EP-1', **kw):
        """The campaign reconcile as fleet_dispatch_initiative runs it."""
        if self.queue.exists():
            self.queue.unlink()
        return self.bash(
            f'FLEET_RECONCILE_EPIC="{epic}" FLEET_RECONCILE_TIDS=T-1 '
            f'fleet_reconcile_orphans "{self.logs}" "{self.queue}" "" "" '
            f'"{mark}"', **kw)

    def test_a_persons_dispatch_is_not_refused_by_the_switch(self):
        """Two users: a person's resume is not asked about auto-restart,
        whatever the switch says; the restart cap still holds."""
        self.log()
        for said in (None, '', 'false'):
            with self.subTest(said=said):
                out = self.by_person(FLEET_AUTO_RESTART=said)
                self.assertEqual(self.queued(), ['T-1'], out)
                self.log()             # the restart marker is not counted
        ask = 'unset FLEET_AUTO_RESTART; fleet_can_restart T-1 "{}" {}' \
              ' && echo yes'
        self.assertIn('yes', self.bash(ask.format(self.logs, 'person')))
        self.assertNotIn('yes', self.bash(ask.format(self.logs, '""')))
        self.log(text=CRASHED + f'{NOW}|META|fleet-restart|info|restart x\n'
                 * 2)
        self.assertIn('restart cap reached',
                      self.bash(ask.format(self.logs, 'person')))

    def test_fleetds_own_restarts_stay_refused(self):
        """Two users, switch unset: the start-up scan, an epic scope with no
        mark (auto-dispatch), a mark with no epic scope, a word other than
        `person`, and a mark inside a fleetd worker or an agent session
        (human_terminal_agent_context) are all refused."""
        self.log()
        self.record()
        cases = {
            'start-up': lambda: self.from_fleetd(FLEET_AUTO_RESTART=None),
            'epic, no mark': lambda: self.by_person(
                mark='', FLEET_AUTO_RESTART=None),
            'mark, no epic': lambda: self.by_person(
                epic='', FLEET_AUTO_RESTART=None),
            'other word': lambda: self.by_person(
                mark='true', FLEET_AUTO_RESTART=None),
            'worker pid': lambda: self.by_person(
                FLEET_AUTO_RESTART=None, FLEET_WORKER_PID='4242'),
            'worker generation': lambda: self.by_person(
                FLEET_AUTO_RESTART=None, FLEET_GENERATION='3'),
            'agent session': lambda: self.by_person(
                FLEET_AUTO_RESTART=None, CLAUDE_CODE_SESSION_ID='s-1'),
        }
        for name, run in cases.items():
            with self.subTest(name=name):
                self.assertIn('auto-restart disabled', run())
                self.assertEqual(self.queued(), [])

    def test_one_user_a_persons_resume_restarts(self):
        """One user (fleet 0.139.11): a person's resume is not asked about
        auto-restart either. Unset is off here (dispatch sources the
        pipeline's config.sh, which sets it to false), so before, a crashed
        child was never restarted by `fleet-dispatch.sh <EPIC> --resume`.
        Without the mark the switch decides, as before."""
        self.log()
        for said, unmarked in (('true', ['T-1']), ('false', []), (None, []),
                               ('', [])):
            for mark, queued in (('person', ['T-1']), ('', unmarked)):
                with self.subTest(said=said, mark=mark):
                    out = self.by_person(mark=mark, two=False,
                                         FLEET_AUTO_RESTART=said)
                    self.assertEqual(self.queued(), queued, out)
                    self.log()

    def test_one_user_fleetds_own_restarts_follow_the_switch(self):
        """One user, switch off: fleetd's start-up scan, an epic scope with
        no mark (auto-dispatch), and a mark inside a fleetd worker or an
        agent session are refused; the restart cap holds for a person."""
        self.log()
        cases = {
            'start-up': lambda: self.from_fleetd(
                two=False, FLEET_AUTO_RESTART='false'),
            'epic, no mark': lambda: self.by_person(
                mark='', two=False, FLEET_AUTO_RESTART='false'),
            'worker pid': lambda: self.by_person(
                two=False, FLEET_AUTO_RESTART='false',
                FLEET_WORKER_PID='4242'),
            'worker generation': lambda: self.by_person(
                two=False, FLEET_AUTO_RESTART='false', FLEET_GENERATION='3'),
            'agent session': lambda: self.by_person(
                two=False, FLEET_AUTO_RESTART='false',
                CLAUDE_CODE_SESSION_ID='s-1'),
        }
        for name, run in cases.items():
            with self.subTest(name=name):
                run()
                self.assertEqual(self.queued(), [])
        ask = 'FLEET_AUTO_RESTART=false; fleet_can_restart T-1 "{}" {}' \
              ' && echo yes'
        self.assertIn('yes', self.bash(ask.format(self.logs, 'person'),
                                       two=False))
        self.assertNotIn('yes', self.bash(ask.format(self.logs, '""'),
                                          two=False))
        # The flow.sh mutex still defers a person's restart.
        held = '_flow_mutex_held() { return 0; }\n'
        out = self.bash(held + ask.format(self.logs, 'person'), two=False)
        self.assertNotIn('yes', out)
        self.assertIn('flow.sh mutex held', out)
        if self.queue.exists():
            self.queue.unlink()
        out = self.bash(
            held + 'FLEET_RECONCILE_EPIC=EP-1 FLEET_RECONCILE_TIDS=T-1 '
            f'fleet_reconcile_orphans "{self.logs}" "{self.queue}" "" "" '
            'person', two=False, FLEET_AUTO_RESTART='false')
        self.assertEqual(self.queued(), [], out)
        self.log(text=CRASHED + f'{NOW}|META|fleet-restart|info|restart x\n'
                 * 2)
        self.assertIn('restart cap reached',
                      self.bash(ask.format(self.logs, 'person'), two=False))

    def test_one_user_split_layout_is_left_as_it_is(self):
        self.log()
        self.assertEqual(self.from_fleetd(two=False), '')
        self.assertEqual(self.queued(), [])


class Reconcile(sps._Base):
    """fleetd's own calls, with the real fleet-reconcile.sh."""

    def setUp(self):
        super().setUp()
        self.deployment()
        driver = self.root / 'spawner-run'
        driver.write_text(spr.DRIVER.format(
            python=sys.executable, plugin=str(spr.PLUGIN),
            file=str(self.root / 'deployment.json'), top=str(self.root),
            log=str(self.root / 'asked')))
        driver.chmod(0o755)
        # The path of the deployment file is a constant of fleet-config.sh,
        # never read from the environment: set after sourcing.
        self.lib = self.root / 'lib'
        self.lib.mkdir()
        (self.lib / 'fleet-reconcile.sh').write_text(
            f'source "{LIB}/fleet-reconcile.sh"\n'
            f'_FLEET_DEPLOYMENT_FILE="{self.root}/deployment.json"\n'
            f'_FLEET_SPAWNER_RUN="{driver}"\n'
            '_flow_mutex_held() { return 1; }\n')
        self.log.write_text(CRASHED)
        os.environ['FLEET_AUTO_RESTART'] = 'true'

    def fleetd(self):
        sup = self.sup()
        del sup.reconcile_orphaned_tickets     # the real one
        sup._fleet_lib_dir = self.lib
        return sup

    def queued(self):
        return [e['tid'] for e in sup_mod._read_queue_entries(self.state)]

    def test_start_up_scan(self):
        store(self.state)
        self.fleetd().reconcile_orphaned_tickets()
        self.assertIn(NEVER, self.out.getvalue())
        self.assertEqual(self.queued(), [])
        store(self.state, workers=['T-1'])
        self.fleetd().reconcile_orphaned_tickets()
        self.assertEqual(self.queued(), ['T-1'], self.out.getvalue())

    def test_the_scoped_reconcile_after_a_reap_passes_by_itself(self):
        """Nothing is written by the test: the start of the worker is the
        record."""
        sup = self.fleetd()
        pid, session = self.worker('exit 1')
        sup._children.add(tid='T-1', pid=pid, generation=1, reason='x',
                          adopted=False, session_id=session)
        sup_mod._store_record_spawn(
            str(self.state), 'T-1', pid, 1, 'x', session)
        self.reap_until_exit(sup)
        self.assertEqual(self.queued(), ['T-1'],
                         self.out.getvalue() + self.err.getvalue())
        self.assertIn('|fleet-restart|', self.log.read_text())


class AskedAgain(sps._Base):
    """fleetd keeps a ticket whose record gave no answer, and asks again."""

    def test_wait_doubles_and_ends(self):
        sup = self.sup()
        del sup.reconcile_orphaned_tickets     # the real one
        said = [NO_ANSWER + ', left alone this time\n']
        asked = []

        def run(_name, _cmd, **kw):
            asked.append(kw['env']['FLEET_RECONCILE_TIDS'])
            if said[0] is None:
                raise OSError('no')
            return mock.Mock(returncode=0, stdout=said[0], stderr='')

        clock = [1000.0]
        with mock.patch.object(sup_mod._helper, 'run_helper', run), \
                mock.patch.object(sup_mod.time, 'monotonic',
                                  lambda: clock[0]):
            sup._reconcile_again_pass()
            self.assertEqual(asked, [])        # nothing is waiting
            sup.reconcile_orphaned_tickets()   # the start-up scan
            for wait in (60, 120, 240, 480, 900, 900):
                clock[0] += wait - 1
                before = len(asked)
                sup._reconcile_again_pass()
                self.assertEqual(len(asked), before)
                clock[0] += 1
                sup._reconcile_again_pass()
                self.assertEqual(asked[before:], ['T-1'])
            # A reconcile that fails keeps the ticket; another ticket's
            # scoped reconcile does too.
            said[0] = None
            clock[0] += 900
            sup._reconcile_again_pass()
            said[0] = ''
            sup.reconcile_orphaned_tickets(scope_tids=['T-2'])
            self.assertEqual(sup._reconcile_unanswered, {'T-1'})
            clock[0] += 900
            sup._reconcile_again_pass()
            self.assertEqual(sup._reconcile_unanswered, set())
            count = len(asked)
            clock[0] += 9000
            sup._reconcile_again_pass()
            self.assertEqual(len(asked), count)

    def test_one_user_keeps_nothing(self):
        sup = self.sup(None)
        del sup.reconcile_orphaned_tickets
        with mock.patch.object(
                sup_mod._helper, 'run_helper', return_value=mock.Mock(
                    returncode=0, stdout=NO_ANSWER, stderr='')):
            sup.reconcile_orphaned_tickets()
        self.assertEqual(sup._reconcile_unanswered, set())


class RecorderDriver(unittest.TestCase):
    """The recorder board driver is not available with two users: one line
    when fleetd starts, and only then."""

    def notice(self, two_user, drivers):
        with mock.patch.object(pusher_mod._helper, 'two_user',
                               lambda: two_user), \
                mock.patch.dict(os.environ, {'FLEET_BOARD_DRIVERS': drivers}):
            return pusher_mod.recorder_notice()

    def test_said_only_with_two_users_and_the_driver_named(self):
        self.assertIn('not available with two users',
                      self.notice(True, 'linear, recorder'))
        self.assertEqual(self.notice(True, 'linear'), '')
        self.assertEqual(self.notice(False, 'linear,recorder'), '')


if __name__ == '__main__':
    unittest.main()
