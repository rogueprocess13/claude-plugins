"""A queue entry with `wait_for_blockers: true` waits for its blockers in a
deployment that is not managed (dispatch-faults-everywhere, slice B1).

Before, only a managed fleetd asked; with no deployment file such an entry
started at once. Now the queue pass asks `blockers.Blockers` with
`blockers.NO_LEDGER`, so a blocker is done by the rule of
`ticket_pipeline_merge_state`, as `fleet_dispatch_initiative` judges it. An
entry without the flag is not looked at.

Drives the real supervisor through the cycle-trace harness, with no
deployment file and FLEET_CONTROL_FACTS off. No worker is forked, no model
runs, nothing leaves the machine.
"""

import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))

from fleetd import blockers  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402

PLUGIN = HERE.parent.parent
TAP_LIB = PLUGIN.parent / 'ticket-auto-pipeline' / 'lib'


def stamp(offset=0):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(
        time.time() + offset))


class _Case(unittest.TestCase):

    def harness(self, blocked_by=None, max_concurrent=3):
        h = ct.Harness('simple')
        h.__enter__()
        self.addCleanup(h.__exit__, None, None, None)
        self.assertFalse(h.sup._deployment.managed)
        h.sup._max_concurrent = max_concurrent
        self.told = []
        h.sup._notify_control = (
            lambda tid, text: self.told.append((tid, text)) or True)
        self.manifests = {tid: {'blocked_by': on} for tid, on
                          in (blocked_by or {}).items()}
        self.words, self.asked, self.timeouts = {}, [], []
        self.now = [1000.0]

        def word(tid, timeout):
            self.asked.append(tid)
            self.timeouts.append(timeout)
            return self.words.get(tid, ('not-complete', False))
        # The supervisor's own pass budget, with a clock of the test's.
        # (Read with a default so that the base version fails on what it
        # does, not on a missing attribute.)
        budget = getattr(h.sup._blockers, '_pass_secs', None)
        h.sup._blockers = blockers.Blockers(
            self.manifests.get, word, lambda: self.now[0],
            **({} if budget is None else {'pass_secs': budget}))
        return h

    def put(self, h, *entries):
        with open(sup_mod._queue_file_path(h.state_dir), 'a') as queue:
            for entry in entries:
                queue.write(json.dumps(
                    {'reason': 'planned-dispatch from E-1',
                     'timestamp': stamp(), **entry}) + '\n')

    def wait(self, h, *tids):
        self.put(h, *({'tid': tid, 'wait_for_blockers': True}
                      for tid in tids))

    def queued(self, h):
        return [e['tid'] for e in sup_mod._read_queue_entries(h.state_dir)]

    def run_pass(self, h):
        """One queue pass and one hold pass, the dispatch left out."""
        started = []
        self.now[0] += 1000
        with mock.patch.object(h.sup, '_dispatch_phase_locked',
                               lambda tid, reason: started.append(tid)
                               or True), h.sup._state_lock:
            h.sup._consume_queue_locked()
        h.sup._spawn_hold_pass()
        h.sup._sync_health()
        return started

    def health(self, h):
        handler = sup_mod.HealthHandler.__new__(sup_mod.HealthHandler)
        sent = []
        handler._send_json = lambda code, body: sent.append(body)
        handler.supervisor = h.sup
        handler.supervisor_state = h.sup._health_state
        handler.server = None
        handler._handle_health()
        return sent[0]

    def rows(self, h):
        return {row['tid']: [(b['tid'], b['code']) for b in row['blockers']]
                for row in self.health(h)['blocked']}


class Waits(_Case):

    def test_the_fault(self):
        """No deployment file: T-2 waits for T-1, which is not done. Before
        this slice it started at once."""
        h = self.harness({'T-2': ['T-1']})
        self.wait(h, 'T-2')
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.queued(h), ['T-2'])
        self.assertEqual(self.rows(h), {'T-2': [('T-1', 'NOT_DONE')]})
        row = self.health(h)['blocked'][0]
        self.assertRegex(row['since'], r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$')
        self.assertEqual(self.asked, ['T-1'])
        self.words['T-1'] = ('merged', True)
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(self.queued(h), [])
        self.assertEqual(self.health(h)['blocked'], [])
        self.assertEqual(self.told, [])

    def test_a_chain_of_three(self):
        h = self.harness({'T-1': [], 'T-2': ['T-1'], 'T-3': ['T-2']})
        self.wait(h, 'T-3', 'T-2', 'T-1')
        self.assertEqual(self.run_pass(h), ['T-1'])
        self.assertEqual(self.asked, [])     # T-1 and T-2 were queued
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.rows(h), {'T-2': [('T-1', 'NOT_DONE')],
                                        'T-3': [('T-2', 'NOT_DONE')]})
        self.words['T-1'] = ('merged', True)
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(self.run_pass(h), [])
        self.words['T-2'] = ('no-pr', True)
        self.assertEqual(self.run_pass(h), ['T-3'])
        self.assertEqual(self.queued(h), [])
        self.assertEqual(self.told, [])

    def test_what_the_script_says(self):
        """Each word of `ticket_pipeline_merge_state`; the ones that need a
        person are told once per ticket and code."""
        for word, code, person in (
                ('open', 'NOT_MERGED', False),
                ('closed', 'PR_CLOSED', True),
                ('merged-other-base', 'PR_OTHER_BASE', True),
                ('cancelled', 'CANCELLED', True),
                ('not-complete', 'NOT_DONE', False),   # no log
                ('', 'NOT_KNOWN', False)):
            with self.subTest(word=word):
                h = self.harness({'T-2': ['T-1']})
                self.words['T-1'] = (word, False)
                self.wait(h, 'T-2')
                self.assertEqual(self.run_pass(h), [])
                self.assertEqual(self.run_pass(h), [])
                self.assertEqual(self.rows(h), {'T-2': [('T-1', code)]})
                self.assertEqual([tid for tid, _text in self.told],
                                 ['T-2'] if person else [])
                if person:
                    self.assertIn(f'Code: {code}.', self.told[0][1])

    def test_a_circle(self):
        h = self.harness({'T-2': ['T-3'], 'T-3': ['T-2']})
        self.wait(h, 'T-2', 'T-3')
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.rows(h), {'T-2': [('T-3', 'WAIT_CIRCLE')],
                                        'T-3': [('T-2', 'WAIT_CIRCLE')]})
        self.assertEqual(len(self.told), 1)
        self.assertIn('WAIT_CIRCLE', self.told[0][1])
        self.assertEqual(self.asked, [])

    def test_an_unreadable_list(self):
        h = self.harness()
        self.wait(h, 'T-2')
        for manifest in (None, {'blocked_by': 'T-1'}, {'blocked_by': [1]}):
            self.manifests['T-2'] = manifest
            self.assertEqual(self.run_pass(h), [], manifest)
            self.assertEqual(self.rows(h),
                             {'T-2': [('', 'BLOCKERS_UNREADABLE')]})
        self.assertEqual(len(self.told), 1)
        self.manifests['T-2'] = {'blocked_by': []}
        self.assertEqual(self.run_pass(h), ['T-2'])

    def test_a_pass_spends_five_seconds_at_most(self):
        h = self.harness({f'T-{n}': [f'OLD-{n}'] for n in range(1, 4)})
        self.assertEqual(h.sup._blockers._pass_secs, 5)
        self.wait(h, 'T-1', 'T-2', 'T-3')

        def slow(tid, timeout):
            self.asked.append(tid)
            self.timeouts.append(timeout)
            self.now[0] += 3
            return 'open', False
        h.sup._blockers._merge_state = slow
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.asked, ['OLD-1'])
        self.assertEqual(self.timeouts, [5])
        self.assertEqual(self.rows(h)['T-3'], [('OLD-3', 'NOT_LOOKED_AT')])

    def test_the_real_rule_is_asked(self):
        """The supervisor's own `Blockers`: the manifest and the script
        through `gate_hold`, with no ledger."""
        h = ct.Harness('simple')
        h.__enter__()
        self.addCleanup(h.__exit__, None, None, None)
        asked = []
        manifests = {'T-2': {'blocked_by': ['T-1']}}

        def merge_state(tid, log_dir, timeout=30):
            asked.append((tid, timeout))
            return 'open', False
        self.put(h, {'tid': 'T-2', 'wait_for_blockers': True})
        with mock.patch.object(gate_hold, 'read_merge_state', merge_state), \
                mock.patch.object(gate_hold, '_read_ticket_manifest',
                                  lambda tid, **kw: manifests.get(tid)), \
                mock.patch.object(h.sup, '_dispatch_phase_locked') as go, \
                h.sup._state_lock:
            h.sup._consume_queue_locked()
        go.assert_not_called()
        self.assertEqual([tid for tid, _t in asked], ['T-1'])
        self.assertLessEqual(asked[0][1], 5)
        self.assertEqual(h.sup._blocked, {'T-2': [('T-1', 'NOT_MERGED')]})


class Slots(_Case):

    def test_a_waiting_entry_uses_no_slot(self):
        h = self.harness({'T-2': ['T-1']}, max_concurrent=1)
        self.wait(h, 'T-2')
        self.put(h, {'tid': 'T-9'})
        self.assertEqual(self.run_pass(h), ['T-9'])
        self.assertEqual(self.queued(h), ['T-2'])

    def test_an_entry_without_the_flag_is_not_looked_at(self):
        for more in ({}, {'wait_for_blockers': False},
                     {'wait_for_blockers': 'true'}):
            with self.subTest(more=more):
                h = self.harness({'T-2': ['T-1']})
                self.manifests['T-2']['stage'] = 'Canceled'
                read = []
                h.sup._blockers._manifest = (
                    lambda tid, read=read: read.append(tid))
                self.put(h, {'tid': 'T-2', **more})
                self.assertEqual(self.run_pass(h), ['T-2'])
                self.assertEqual((read, self.asked), ([], []))

    def test_queue_depth_counts_what_may_start(self):
        h = self.harness({'T-2': ['T-1'], 'T-3': ['T-1']}, max_concurrent=0)
        self.run_pass(h)
        self.assertEqual((self.health(h)['queue_depth'],
                          self.health(h)['queue_waiting']), (0, 0))
        h.sup._max_concurrent = 1
        self.wait(h, 'T-2', 'T-3')
        self.put(h, {'tid': 'T-1'}, {'tid': 'T-4'})
        self.run_pass(h)                     # T-1 starts
        got = self.health(h)
        self.assertEqual((got['queue_depth'], got['queue_waiting']), (1, 2))
        self.assertEqual(got['capabilities'], ['queue-waits'])


class PersonNotices(_Case):

    def test_a_cancelled_waiting_ticket_is_dropped_once(self):
        h = self.harness({'T-2': ['T-1']})
        self.manifests['T-2']['stage'] = 'Canceled'
        self.wait(h, 'T-2')
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.queued(h), [])
        self.run_pass(h)
        self.assertEqual([tid for tid, _text in self.told], ['T-2'])
        self.assertIn('is cancelled', self.told[0][1])
        self.assertEqual(self.asked, [])

    def test_the_long_wait_notice_comes_once(self):
        h = self.harness({'T-2': ['T-1']})
        queue = sup_mod._queue_file_path(h.state_dir)
        self.wait(h, 'T-2')
        self.run_pass(h)
        self.run_pass(h)
        self.assertEqual(self.told, [])
        for hours in (23, 25):
            queue.write_text(json.dumps(
                {'tid': 'T-2', 'reason': 'x', 'wait_for_blockers': True,
                 'timestamp': stamp(-hours * 3600)}) + '\n')
            self.run_pass(h)
            if hours == 23:
                self.assertEqual(self.told, [])
        for _ in range(3):
            self.run_pass(h)
        self.assertEqual(len(self.told), 1)
        self.assertEqual(self.told[0][0], 'T-2')
        self.assertIn('more than 24 hours for T-1', self.told[0][1])
        self.assertIn('Code: LONG_WAIT.', self.told[0][1])
        # FLEET_ABANDON_WARN_HOURS=2: 48 hours.
        with mock.patch.dict(os.environ, {'FLEET_ABANDON_WARN_HOURS': '2'}):
            self.assertEqual(blockers.long_wait_secs(), 48 * 3600)

    def test_the_age_comes_from_the_entry_and_survives_a_restart(self):
        """A fleetd restart does not start the wait again: its age is the
        entry's own `timestamp`, so the long-wait notice still comes."""
        h = self.harness({'T-2': ['T-1']})
        queued_at = stamp(-25 * 3600)
        self.put(h, {'tid': 'T-2', 'wait_for_blockers': True,
                     'timestamp': queued_at})
        h.sup = sup_mod.Supervisor(
            state_dir=str(h.state_dir), pidfile=str(h.state_dir / 'r.pid'),
            spawn_enabled=True, max_concurrent=3, claude_bin='claude')
        h.sup._notify_control = (
            lambda tid, text: self.told.append((tid, text)) or True)
        h.sup._blockers = blockers.Blockers(
            self.manifests.get, lambda tid, timeout: ('not-complete', False),
            lambda: self.now[0], pass_secs=5)
        self.run_pass(h)
        self.run_pass(h)
        self.assertEqual([t for t, _x in self.told], ['T-2'])
        self.assertIn('LONG_WAIT', self.told[0][1])
        self.assertIn('fleet-start.sh T-2', self.told[0][1])
        self.assertEqual(self.health(h)['blocked'][0]['since'], queued_at)

    def test_an_unusable_time_is_first_seen(self):
        for ts in (None, 'yesterday', '2026-13-40T00:00:00Z',
                   stamp(3 * 3600)):
            with self.subTest(ts=ts):
                h = self.harness({'T-2': ['T-1']})
                entry = {'tid': 'T-2', 'wait_for_blockers': True,
                         'timestamp': ts}
                if ts is None:
                    del entry['timestamp']
                with open(sup_mod._queue_file_path(h.state_dir), 'a') as q:
                    q.write(json.dumps(entry) + '\n')
                before = time.time()
                self.run_pass(h)
                self.assertGreaterEqual(h.sup._blocked_since['T-2'],
                                        before - 1)
                self.assertEqual(self.told, [])

    def test_a_ticket_that_waits_no_more_is_forgotten(self):
        h = self.harness({'T-2': ['T-1']})
        self.wait(h, 'T-2')
        self.run_pass(h)
        self.words['T-1'] = ('merged', True)
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(h.sup._blocked_since, {})


class Switch(unittest.TestCase):

    def test_written_at_start_removed_at_stop(self):
        with ct.Harness('simple') as h:
            path = control_state.path('queue-waits-switch',
                                      str(h.state_dir))
            self.assertEqual(path.name, 'fleetd-queue-waits.on')
            h.sup.queue_waits_switch_write()
            text = path.read_text()
            self.assertIn(f'FLEETD_PID={os.getpid()}\n', text)
            start = Path('/proc/self/stat').read_text().rsplit(
                ') ', 1)[1].split()[19]
            self.assertIn(f'FLEETD_START={start}\n', text)
            h.sup.queue_waits_switch_remove()
            self.assertFalse(path.exists())

    def test_another_fleetd_s_file_is_left(self):
        with ct.Harness('simple') as h:
            path = control_state.path('queue-waits-switch',
                                      str(h.state_dir))
            h.sup.queue_waits_switch_write()
            path.write_text('FLEETD_PID=1\nFLEETD_START=5\n')
            h.sup.queue_waits_switch_remove()
            self.assertEqual(path.read_text(),
                             'FLEETD_PID=1\nFLEETD_START=5\n')

    def test_the_run_loop_writes_and_removes_it(self):
        """`Supervisor.run_observe` writes the file before its first cycle and
        removes it in its `finally`."""
        import inspect
        text = inspect.getsource(sup_mod.Supervisor.run_observe)
        at = text.index('self.queue_waits_switch_write()')
        self.assertLess(at, text.index('HealthServer('))
        self.assertGreater(text.index('self.queue_waits_switch_remove()'),
                           text.index('finally:'))


class WayOut(_Case):
    """dispatch-faults-everywhere B2, task 5.2a: a person's `fleet-start.sh`
    re-stamps the entry and drops `wait_for_blockers`, so the person's start
    is the way out of a wait."""

    @unittest.skipUnless(shutil.which('script'), 'needs script(1)')
    def test_a_waiting_entry_re_stamped_by_fleet_start_starts_next_cycle(self):
        h = self.harness({'T-2': ['T-1']})
        self.wait(h, 'T-2')
        self.assertEqual(self.run_pass(h), [])
        self.assertEqual(self.queued(h), ['T-2'])
        repos = Path(tempfile.mkdtemp(prefix='fleet-start-'))
        self.addCleanup(shutil.rmtree, repos, True)
        clean = {k: v for k, v in os.environ.items()
                 if k not in ('CLAUDE_CODE_SESSION_ID', 'FLEET_WORKER_PID',
                              'FLEET_GENERATION', 'FLEET_CONTROL_STATE_DIR',
                              'FLEET_STATE_DIR')}
        clean.update(REPOS_ROOT=str(repos), TICKET_LIB_SYNC_CHECK='off')
        subprocess.run(
            ['bash', '-c', 'source "$1" && write_ticket_manifest T-2 E-1 '
             'bug \'["T-1"]\' >/dev/null', '_',
             str(TAP_LIB / 'manifest-write.sh')],
            env=clean, check=True, timeout=30)
        # A person at a terminal: a pseudo-terminal, no agent names.
        cmd = ' '.join(shlex.quote(a) for a in (
            'env', f'FLEET_PIPELINE_LOG_DIR={h.state_dir}',
            f'FLEET_INSTANCE_ID={sup_mod.FLEET_INSTANCE_ID}',
            'bash', str(PLUGIN / 'bin' / 'fleet-start.sh'), 'T-2'))
        done = subprocess.run(['script', '-qec', cmd, '/dev/null'],
                              env=clean, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        [entry] = sup_mod._read_queue_entries(h.state_dir)
        self.assertIs(entry['wait_for_blockers'], False)
        self.assertEqual(entry['by'], 'person')
        # T-1 is still not done: the person's start goes on anyway.
        self.assertEqual(self.run_pass(h), ['T-2'])
        self.assertEqual(self.queued(h), [])


class DispatchAnswer(unittest.TestCase):
    """`dispatch_epic` (POST /dispatch) passes the fixed word
    `--queue-waits` and returns the waiting and requeued children."""

    def test_the_word_is_fixed_and_the_answer_names_the_waits(self):
        out = ('  enqueued T-1 (priority=0)\n'
               '  waiting T-2 (queued; waits for T-1: not yet Done)\n'
               '  waiting T-3 (queued; waits for T-2: not yet Done)\n'
               '  requeued T-3\n'
               'fleet_dispatch: resumed 0 | dead-lettered 0 | blocked 0 | '
               'not_ready 0 | waiting 2 | requeued 1 | enqueued 1 ticket(s) '
               'for E-1\n')
        with ct.Harness('simple') as h:
            seen = []

            def fake(argv, extra_env=None, **_kw):
                seen.append((argv, extra_env))
                return 0, out, ''
            # A request whose epic id holds the word gets it as a value
            # only: the command text is the same.
            for epic in ('E-1', 'E-1 --queue-waits --resume'):
                with mock.patch.object(h.sup, '_bash_dispatch', fake), \
                        mock.patch.object(h.sup, '_consume_queue_locked',
                                          lambda: []):
                    got = h.sup.dispatch_epic(epic)
            (text_a, env_a), (text_b, env_b) = seen
            self.assertEqual(text_a, text_b)
            self.assertEqual(text_a[0].count('--queue-waits'), 1)
            self.assertNotIn('--resume', text_a[0])
            self.assertNotIn('E-1', ' '.join(text_a))
            self.assertEqual(env_b['FLEET_DISPATCH_EPIC'],
                             'E-1 --queue-waits --resume')
        self.assertEqual(got['queued'], ['T-1'])
        self.assertEqual(got['waiting'], ['T-2', 'T-3'])
        self.assertEqual(got['requeued'], ['T-3'])
        self.assertEqual(got['blocked'], [])

    def test_the_http_body_is_read_for_three_keys_only(self):
        import inspect
        text = inspect.getsource(sup_mod.HealthHandler._handle_dispatch)
        self.assertEqual(sorted(set(
            __import__('re').findall(r"data\.get\('(\w+)'", text))),
            ['dry_run', 'epic_id', 'resume'])


class BlockerRuleParity(unittest.TestCase):
    """The blocker rule of fleetd when not managed (`blockers.NO_LEDGER`, the
    script word through `gate_hold.read_merge_state`) and of
    `fleet_dispatch_initiative` agree, state by state: a child that fleetd
    would start is one the dispatch queues ready, and one fleetd holds is one
    the dispatch queues to wait."""

    STATES = ('merged', 'no-pr', 'open', 'closed', 'merged-other-base',
              'unknown', 'no-log', 'running', 'cancelled')

    def seed(self, root, ws, state):
        lines = []
        if state not in ('no-log',):
            lines.append('2026-01-01T00:00:00Z|META|schema|info|1')
        if state == 'running':
            lines.append('2026-01-01T00:00:01Z|EXEC|exec|start|x')
        if state in ('merged', 'open', 'closed', 'merged-other-base',
                     'unknown'):
            lines += [
                '2026-01-01T00:00:01Z|META|branch-context|info|'
                'branch=feat/b;base=develop',
                '2026-01-01T00:00:02Z|META|pr-created|info|'
                '{"pr":7,"url":null,"repo":"o/r"}']
        if state not in ('no-log', 'running'):
            lines.append('2026-01-01T00:00:09Z|META|outcome|info|'
                         'completed: STEP_6')
        if lines:
            (ws / 'B-1-pipeline.log').write_text('\n'.join(lines) + '\n')
        merge = {'merged': ('merged', 'develop'),
                 'merged-other-base': ('merged', 'main'),
                 'open': ('open', ''), 'closed': ('closed', '')}.get(state)
        if merge:
            (ws / 'runs.jsonl').write_text(json.dumps(
                {'kind': 'merge', 'tid': 'B-1', 'pr': 7, 'repo': 'o/r',
                 'state': merge[0], 'base': merge[1]}) + '\n')
        script = (
            'source "$1" && '
            'write_epic_manifest E-1 epic/x per-ticket manual \'["C-1"]\' '
            '>/dev/null && stamp_epic_dispatch E-1 >/dev/null && '
            'write_ticket_manifest C-1 E-1 bug \'["B-1"]\' >/dev/null && '
            'write_ticket_manifest B-1 E-0 bug \'[]\' >/dev/null')
        subprocess.run(['bash', '-c', script, '_',
                        str(TAP_LIB / 'manifest-write.sh')],
                       env=self.env, check=True, timeout=30)
        for tid, more in (('C-1', {'ready': {
                'status': 'ready', 'checked_at': '2026-01-01T00:00:00Z',
                'missing': [], 'advisory': [], 'waived': {}}}),
                ('B-1', {'stage': 'Canceled'} if state == 'cancelled'
                 else {})):
            path = self.manifest_path(root, tid)
            data = json.loads(path.read_text())
            data.update(more)
            path.write_text(json.dumps(data))

    def manifest_path(self, root, tid):
        [path] = list(root.glob(f'.ticket-auto/initiatives/*/tickets/{tid}/'
                                'planner/manifest.json'))
        return path

    def test_each_state(self):
        for state in self.STATES:
            with self.subTest(state=state):
                tmp = Path(tempfile.mkdtemp(prefix='blocker-parity-'))
                self.addCleanup(shutil.rmtree, tmp, True)
                root, ws = tmp / 'repos', tmp / 'logs'
                root.mkdir()
                ws.mkdir()
                self.env = {k: v for k, v in os.environ.items()
                            if k not in ('CLAUDE_CODE_SESSION_ID',
                                         'FLEET_WORKER_PID',
                                         'FLEET_CONTROL_STATE_DIR',
                                         'FLEET_STATE_DIR')}
                self.env.update(REPOS_ROOT=str(root),
                                FLEET_PIPELINE_LOG_DIR=str(ws),
                                FLEET_INSTANCE_ID='t',
                                TICKET_LIB_SYNC_CHECK='off',
                                FLEET_EPIC_BRANCH_SYNC='false',
                                FLEET_DRY_RUN='true')
                self.seed(root, ws, state)
                out = subprocess.run(
                    ['bash', '-c', 'source "$1" >/dev/null 2>&1; '
                     'get_issue() { return 1; }; '
                     'fleet_dispatch_initiative E-1 "$2" --queue-waits',
                     '_', str(PLUGIN / 'lib' / 'fleet-dispatch.sh'),
                     str(ws)],
                    env=self.env, capture_output=True, text=True,
                    timeout=120).stdout
                ready = '"tid":"C-1"' in out and 'would enqueue:' in out
                waits = '  would wait C-1 ' in out
                self.assertNotEqual(ready, waits, out)
                with mock.patch.dict(os.environ, self.env, clear=True):
                    rule = blockers.Blockers(
                        lambda tid: json.loads(
                            self.manifest_path(root, tid).read_text()),
                        lambda tid, timeout: gate_hold.read_merge_state(
                            tid, ws, lib_dir=TAP_LIB, timeout=30),
                        pass_secs=60)
                    rule.begin_pass()
                    held = rule.open_of('C-1', blockers.NO_LEDGER,
                                        lambda: [])
                self.assertEqual(not held, ready, (state, held, out))
                self.assertEqual(
                    ready, state in ('merged', 'no-pr'), (state, out))


if __name__ == '__main__':
    unittest.main()
