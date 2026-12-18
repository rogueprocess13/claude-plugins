"""The guard before every worker start of a managed deployment, the spawn
record before the fork, and the steps that wait (control-enforcement, slice
E2a). The merge is in `test_enforce_merge.py`.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked, no model runs, nothing leaves the machine.
"""

import ast
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import _unmanaged_guard_trace  # noqa: E402
from fleetd import enforce  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import spawn_hold  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402

TID = m.TID
REAL_MERGE = orchestration.run_auto_merge    # the harness has a stub for it
#: The steps whose worker writes the plan: free once the run was started.
PLAN_STEPS = ('STEP_1', 'STEP_1_5', 'STEP_2', 'STEP_2_2')


def aux_spawn(kind):
    return phase_dispatch.PhaseSpawn(
        step_id=kind, step=kind, phase='MAINTENANCE', skill='x', prompt='x',
        env={}, attempt=None, loop_bearing=False, next_phase='', agent='a')


class _Case(unittest.TestCase):
    def harness(self, *args, **kwargs):
        h = m.ManagedHarness(*args, **kwargs)
        h.__enter__()
        self.addCleanup(h.__exit__, None, None, None)
        return h


def dispatch(h, step):
    """One step the way the queue pass and a reap start it."""
    with h.sup._state_lock:
        return h.sup._dispatch_step_locked(
            TID, step, h.table, str(h.log), '', str(h.env_file), 'x')


def every_path(h):
    """(name, call) of every path to a worker of a ticket (design 4.1)."""
    sup, log, env = h.sup, str(h.log), str(h.env_file)

    def aux(kind):
        try:
            sup.spawn_router_aux(TID, aux_spawn(kind), log, env_file=env,
                                 aux={'kind': kind})
        except sup_mod.SpawnError:
            pass

    def direct(step):
        try:
            sup.spawn_phase(TID, step, log, table=h.table, env_file=env)
        except sup_mod.SpawnError:
            pass

    def again():
        direct('STEP_4')                 # leaves the start to be repeated
        assert TID in sup._spawn_retry
        with sup._state_lock:
            sup._spawn_retry_locked(TID)

    def iterate():
        try:
            sup.spawn_pr_iterate(TID, log, env_file=env, table=h.table)
        except sup_mod.SpawnError:
            pass

    def retro():
        needed = router_step.RetroCheck(True, ('x',), False, True, '')
        with mock.patch.object(router_step, 'retro_check',
                               lambda *a, **k: needed), \
                mock.patch.object(sup, 'spawn_phase',
                                  wraps=sup.spawn_phase) as tried:
            dispatch(h, 'STEP_6')
        assert tried.called

    def sequence(index):
        with sup._state_lock:
            sup._dispatch_sequence_locked(TID, 'STEP_5', h.table, log, '',
                                          env, 'x', index)

    yield from ((step, lambda step=step: direct(step))
                for step in enforce.WORKER_STEPS)
    yield 'table step', lambda: dispatch(h, 'STEP_4')
    yield 'plan reviewer', lambda: dispatch(h, 'STEP_2_2')
    yield 'sequence 0', lambda: sequence(0)
    yield 'sequence 1', lambda: sequence(1)
    yield 'pr iterate', iterate
    yield 'again', again
    yield 'inspector', lambda: aux('inspector')
    yield 'prescan', lambda: aux('prescan')
    yield 'another aux', lambda: aux('other')
    yield 'retro', retro                 # the last one: refused, the run ends


class EveryPath(_Case):

    def forked(self, h):
        """The paths of `every_path` that reach `spawn_worker`."""
        real, found = sup_mod.spawn_worker, []
        # The guard alone: the judge before it lets every step through.
        h.sup._judged_locked = lambda *a, **kw: None
        h.sup._retro_refused_locked = lambda tid: ''
        for name, call in every_path(h):
            h.sup._spawn_retry.clear()
            with mock.patch.object(
                    sup_mod, 'spawn_worker',
                    side_effect=lambda *a, **kw: (found.append(name),
                                                  real(*a, **kw))[1]):
                call()
            h.sup._children.remove(TID)
        return found

    def test_no_start_record_no_worker(self):
        self.assertEqual(self.forked(self.harness()), [])

    def test_started_and_no_decision(self):
        """Only the steps before there is a plan, and the prescan. The
        mode wants a person."""
        h = self.harness(complexity='complex',
                         seed=('META|plan-review|info|router',
                               'META|autonomy|info|manual'))
        h.begin()
        # In this order a spawn record of the run is there when the
        # inspector asks.
        self.assertEqual(self.forked(h), [
            *PLAN_STEPS, 'STEP_3_5', 'plan reviewer', 'inspector', 'prescan'])

    def test_the_paths_are_all_there_is(self):
        """A new caller of the two functions that fork must go through the
        guard, and be added here."""
        callers = {}
        for path in sorted(HERE.parent.glob('*.py')):
            tree = ast.parse(path.read_text())
            for func in ast.walk(tree):
                if not isinstance(func, (ast.FunctionDef,
                                         ast.AsyncFunctionDef)):
                    continue
                for node in ast.walk(func):
                    name = getattr(node, 'attr', getattr(node, 'id', ''))
                    if name in ('spawn_worker', 'spawn_phase_worker',
                                'spawn_whole_ticket'):
                        callers.setdefault(name, set()).add(func.name)
        # With phase dispatch on, `spawn_whole_ticket` refuses; the exporter
        # and the observer work on no ticket.
        self.assertEqual(callers, {
            'spawn_worker': {'spawn_whole_ticket', 'spawn_phase_worker',
                             'spawn_router_aux', 'maybe_spawn_otel',
                             'maybe_spawn_observer'},
            'spawn_phase_worker': {'spawn_phase'},
            'spawn_whole_ticket': {'_consume_queue_locked'}})

    def test_the_guard_is_the_last_thing_before_the_fork(self):
        tree = ast.parse((HERE.parent / 'supervisor.py').read_text())
        func = next(n for n in ast.walk(tree)
                    if isinstance(n, ast.FunctionDef)
                    and n.name == 'spawn_phase')
        body = next(n for n in ast.walk(func) if isinstance(n, ast.Try)
                    and 'spawn_phase_worker' in ast.dump(n)).body
        self.assertIn('_enforce_guard', ast.dump(body[0]))
        self.assertIn('spawn_phase_worker', ast.dump(body[1]))


class RecordFirst(_Case):

    def run_to(self, h, *lines):
        for group in lines:
            h.worker(group, 'PASS')

    def test_every_fork_finds_its_own_record(self):
        h = self.harness()
        h.begin()
        h.gate(0)
        h.queue()
        self.run_to(h, ct.APPRAISE, ct.EXEC, ct.IMPLEMENT, ct.VERIFY, (),
                    ('MAINTENANCE|document|done|ok',))
        spawns = [(e['spawn'] if e['sequence_index'] is None
                   else f"{e['spawn']}#{e['sequence_index']}",
                   e['generation']) for e in h.events if 'spawn' in e]
        self.assertEqual([s for s, _g in spawns], [
            'STEP_1', 'STEP_2', 'STEP_4', 'STEP_4_5', 'STEP_4_6',
            'STEP_5#0', 'STEP_5#1'])
        self.assertEqual([records[-1] for _kind, records in h.forks], spawns)
        # One record each, none of them written after the fact.
        self.assertEqual(h.spawn_records(), spawns)
        self.assertEqual(h.spawn_records(late=True), [])

    def test_not_written_no_fork_and_the_step_waits(self):
        h = self.harness()
        h.begin()
        with mock.patch.object(h.rec, 'record_spawn_now',
                               return_value='LEDGER_LOCKED'):
            h.queue()
        self.assertEqual(h.forks, [])
        self.assertEqual((h.waits(), h.position(), h.queued()),
                         ('SPAWN_NOT_RECORDED', 'STEP_1', ['dispatched']))
        h.passes()
        self.assertEqual([r for _k, r in h.forks], [[('STEP_1', 1)]])
        self.assertEqual((h.waits(), h.queued()), ('', []))

    def test_a_worker_with_no_record_stops_its_ticket(self):
        """Its result is not used: no step follows it by itself."""
        h = self.harness()
        h.begin()
        h.queue()
        # A worker of another generation than the recorded one.
        h.sup._children.get(TID)['generation'] = 9
        h.worker(ct.APPRAISE, 'PASS')
        self.assertEqual(len(h.forks), 1)
        [end] = [e for e in h.events if 'terminal' in e]
        self.assertEqual(end['gate_stop_code'], 'SPAWN_RECORD_MISSING')
        # And nothing writes the record now.
        h.drain()
        self.assertEqual(h.spawn_records(), [('STEP_1', 1)])

    def test_adopted_with_a_step_stops_and_without_one_does_not(self):
        h = self.harness()
        missing = h.sup._spawn_record_missing
        self.assertTrue(missing(TID, {'step_id': 'STEP_4', 'generation': 3,
                                      'adopted': True}))
        self.assertFalse(missing(TID, {'step_id': '', 'generation': 3,
                                       'adopted': True}))
        self.assertFalse(missing(TID, {'step_id': 'STEP_4', 'generation': 3,
                                       'aux': {'kind': 'inspector'}}))
        h.sup._deployment = m.TWO_USER
        self.assertFalse(missing(TID, {'step_id': 'STEP_4',
                                       'generation': 3}))

    def test_a_prescan_before_the_first_phase(self):
        """It needs the start record, writes none and is not stopped."""
        h = self.harness()
        h.begin()
        h.sup.spawn_router_aux(TID, aux_spawn('prescan'), str(h.log),
                               env_file=str(h.env_file),
                               aux={'kind': 'prescan'})
        self.assertEqual(h.spawn_records(), [])
        entry = h.sup._children.get(TID)
        self.assertFalse(h.sup._spawn_record_missing(TID, entry))

    def test_a_reap_waits_until_the_ledger_was_read(self):
        """An unread ledger has no record of any start. That is no reason
        to stop a ticket."""
        for state in ('ok', 'fault'):
            h = self.harness()
            h.begin()
            h.queue()
            with mock.patch.multiple(h.rec, _loaded_once=False, state=state):
                self.assertTrue(h.sup._facts_loading())
                h.worker(ct.APPRAISE, 'PASS')
                self.assertFalse([e for e in h.events if 'terminal' in e])
        h.sup._facts = None
        self.assertTrue(h.sup._facts_loading())
        h.sup._deployment = m.TWO_USER
        self.assertFalse(h.sup._facts_loading())


class Waiting(_Case):

    def test_a_refused_inspector_leaves_everything_as_it_was(self):
        h = self.harness()
        h.begin()
        h.queue()
        before = (h.position(), h.queued())
        h.sup._children.remove(TID)
        with mock.patch.object(h.sup._facts, 'spawned_in_run',
                               return_value=False), \
                self.assertRaises(sup_mod.EnforceRefused) as caught:
            h.sup.spawn_router_aux(TID, aux_spawn('inspector'), str(h.log),
                                   aux={'kind': 'inspector'})
        self.assertEqual(caught.exception.code, 'NO_START_RECORD')
        self.assertEqual((h.position(), h.queued()), before)
        self.assertEqual((h.waits(), h.sup._spawn_retry), ('', {}))
        self.assertEqual(len(h.forks), 1)
        # The next step is judged: in manual mode it waits for a person.
        h.add('META|autonomy|info|manual')
        h.observe()
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual(h.hold()['hold_reason'], 'approval-missing')
        self.assertEqual(len(h.forks), 1)

    def test_the_mode_is_not_in_the_way_of_auto(self):
        """`auto`, complex, rough, with a risk: judged like any other."""
        h = self.harness(complexity='complex', seed=(
            'META|complexity|info|complex',
            'META|outcome-label|info|Hard',
            'IMPLEMENT|regression-risk|done|risk=high'))
        h.begin()
        h.observe()
        h.approve()
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual(h.waits(), '')

    def test_another_answer_than_spawn_waits_and_is_asked_each_cycle(self):
        """The guard, when the judge before it gave another answer."""
        h = self.harness(seed=('META|autonomy|info|manual',))
        h.begin()
        h.sup._judged_locked = lambda *a, **kw: None
        self.assertFalse(dispatch(h, 'STEP_4'))
        self.assertEqual((h.waits(), h.queued()),
                         ('JUDGE_AGAIN', ['enforce-resume']))
        self.assertFalse(h.sup._spawn_holds.waits(TID))
        self.assertEqual(h.forks, [])

    def test_codes_of_the_list(self):
        """Every wait code has a text of its own and says it clears."""
        for code in enforce.WAIT_CODES:
            row = {'code': code, 'detail': '', 'since': 0}
            text = spawn_hold.notice_text('T-1', row)
            self.assertIn(code, text)
            self.assertIn('"Enforcement"', text)
            self.assertEqual('every cycle' in text,
                             code in enforce.BRIEF_CODES)
        self.assertEqual(set(spawn_hold._ENFORCE_TEXT),
                         set(enforce.WAIT_CODES))
        doc = (HERE.parent.parent / 'docs'
               / 'control-recorded-facts.md').read_text()
        self.assertIn('## Enforcement', doc)
        for code in enforce.WAIT_CODES:
            self.assertIn(f'`{code}`', doc)

    def test_a_full_disk_keeps_the_step_in_memory(self):
        """T77, the part that waits: neither the record nor the queue can
        be written. Nothing raises, and the step starts later."""
        h = self.harness()
        h.begin()
        full = OSError(28, 'No space left on device')
        with mock.patch.object(h.rec, 'record_spawn_now',
                               return_value='LEDGER_APPEND_FAILED'), \
                mock.patch.object(sup_mod, '_queue_append_entry',
                                  side_effect=full):
            self.assertFalse(dispatch(h, 'STEP_1'))
            h.sup._spawn_hold_pass()
            h.prefetch()
        self.assertEqual((h.forks, h.queued()), ([], []))
        self.assertIn(TID, h.sup._park_pending)
        self.assertEqual(h.waits(), 'STEP_NOT_STORED')
        h.sup._spawn_hold_pass()
        self.assertEqual((h.queued(), h.sup._park_pending),
                         (['enforce-resume'], {}))
        h.passes()
        self.assertEqual(len(h.forks), 1)

    def test_a_position_that_was_not_stored_is_not_queued(self):
        """Queued all the same, the ticket would go on at the step before."""
        h = self.harness(seed=('META|autonomy|info|manual',))
        h.begin()
        with mock.patch.object(sup_mod, '_store_record_position',
                               lambda *a, **kw: None):
            self.assertFalse(dispatch(h, 'STEP_4'))
            self.assertEqual(h.queued(), [])
        h.sup._spawn_hold_pass()
        self.assertEqual((h.position(), h.queued()),
                         ('STEP_4', ['enforce-resume']))

    def test_a_step_in_memory_is_not_overtaken(self):
        """S4 of the code review: the store has the finished step, and
        something else queues the ticket. That step must not run again."""
        h = self.harness(seed=('META|autonomy|info|manual',))
        h.begin()
        sup_mod._store_record_position(str(h.state_dir), TID, 'STEP_2')
        with mock.patch.object(sup_mod, '_store_record_position',
                               lambda *a, **kw: None):
            self.assertFalse(dispatch(h, 'STEP_4'))
            sup_mod._queue_append_entry(h.state_dir, {
                'tid': TID, 'reason': 'click'})
            h.passes(4)
            self.assertEqual(h.forks, [])
            # Not for ever in silence: in health, and told once.
            [row] = h.sup._health_state['spawn_held']
            self.assertEqual((row['tid'], row['code']),
                             (TID, 'STEP_NOT_STORED'))
            self.assertEqual(h.sup._spawn_holds._rows[TID]['told'],
                             ['STEP_NOT_STORED'])
        h.sup._spawn_hold_pass()
        self.assertEqual((h.position(), h.sup._park_pending, h.waits()),
                         ('STEP_4', {}, ''))

    def test_half_a_line_is_taken_back(self):
        h = self.harness()
        queue = sup_mod._queue_file_path(h.state_dir)
        queue.write_text('{"tid":"T-9"}\n')
        real = open

        def short(path, mode='r', *args, **kwargs):
            opened = real(path, mode, *args, **kwargs)
            if str(path) != str(queue) or 'a' not in mode:
                return opened
            write = opened.write

            def half(text):
                write(text[:5])
                opened.flush()
                raise OSError(28, 'No space left on device')
            fake = mock.MagicMock(wraps=opened)
            fake.__enter__.return_value = fake
            fake.__exit__.side_effect = lambda *a: opened.close()
            fake.write = half
            return fake

        for undo in (True, False):
            with mock.patch('builtins.open', short), \
                    self.assertRaises(OSError):
                sup_mod._queue_append_entry(h.state_dir, {'tid': 'T-1'},
                                            undo=undo)
            self.assertEqual(queue.read_text() == '{"tid":"T-9"}\n', undo)

    def test_a_store_with_no_answer_is_not_a_no(self):
        h = self.harness()
        h.begin()
        with mock.patch.object(sup_mod, '_store_do', return_value=None):
            h.passes()
        h.queue()                                  # the store is back
        self.assertEqual(len(h.forks), 1)
        h = self.harness()
        h.begin()
        with mock.patch.object(sup_mod, '_store_ticket_hold_state',
                               return_value=None):
            h.queue()
            self.assertEqual(h.waits(), 'HOLD_STATE_UNKNOWN')
            self.assertEqual((h.forks, h.queued()), ([], ['dispatched']))
        h.passes()
        self.assertEqual((h.waits(), len(h.forks)), ('', 1))

    def test_a_pass_with_no_slow_answer_gives_back_the_queue_order(self):
        """The pass after a slow answer begins after its entry; a pass that
        ends with no slow answer puts the head of the queue first again."""
        h = self.harness()
        queue = sup_mod._queue_file_path(h.state_dir)
        queue.write_text(''.join(
            json.dumps({'tid': f'T-{n}', 'reason': 'dispatched'}) + '\n'
            for n in range(1, 4)))
        for n in range(1, 4):
            h.prefetch(f'T-{n}')
            self.assertEqual(
                h.rec.record_start(f'T-{n}', 1, m.CLICK, 1, 0), '')
        tried = []

        def start(tid, reason):
            tried.append(tid)
            return False

        h.sup._queue_asks_last = 'T-1'      # the last pass was slow at T-1
        with mock.patch.object(h.rec, 'settle', return_value=True), \
                mock.patch.object(h.sup, '_dispatch_phase_locked', start):
            for _ in range(2):
                with h.sup._state_lock:
                    h.sup._consume_queue_locked()
        self.assertEqual(tried, ['T-2', 'T-3', 'T-1', 'T-1', 'T-2', 'T-3'])
        self.assertEqual(h.sup._queue_asks_last, '')

    def test_a_pass_ends_at_the_first_busy_answer(self):
        """Each ticket can cost the main thread seven seconds."""
        h = self.harness()
        queue = sup_mod._queue_file_path(h.state_dir)
        queue.write_text(''.join(
            json.dumps({'tid': f'T-{n}', 'reason': 'dispatched'}) + '\n'
            for n in range(1, 4)))
        for n in range(1, 4):
            h.prefetch(f'T-{n}')
            self.assertEqual(
                h.rec.record_start(f'T-{n}', 1, m.CLICK, 1, 0), '')
        asked, tried, clock = [], [], [1000.0]

        def slow(tid, timeout=2.0):
            asked.append(tid)
            clock[0] += 2
            return False

        def start(tid, reason):
            tried.append(tid)                # its preamble runs here
            try:
                h.sup._enforce_guard(tid, 'STEP_1', 'STEP_1', 1, None)
            except sup_mod.EnforceRefused as exc:
                self.assertEqual(exc.code, 'FACTS_PENDING')
            return False

        def cycle():
            with h.sup._state_lock:
                h.sup._consume_queue_locked()

        with mock.patch.object(h.rec, 'settle', slow), \
                mock.patch.object(h.sup, '_dispatch_phase_locked', start), \
                mock.patch.object(sup_mod.time, 'monotonic',
                                  lambda: clock[0]):
            cycle()
            self.assertEqual(asked, ['T-1'])
            cycle()                  # still busy: nobody is asked
            self.assertEqual(asked, ['T-1'])
            clock[0] += sup_mod.ENFORCE_BUSY_SECS
            cycle()
            self.assertEqual(len(asked), 2)
            # The entry at the head does not take every turn: each pass
            # begins after the entry whose slow answer ended the last one.
            for _ in range(2):
                clock[0] += sup_mod.ENFORCE_BUSY_SECS
                cycle()
            self.assertEqual(asked, ['T-1', 'T-2', 'T-3', 'T-1'])
        # Asked before the preamble, for the start rule.
        self.assertEqual(tried, [])
        self.assertEqual(len(h.queued()), 3)

        # N4: a slow yes costs as much. The ticket starts and the pass ends.
        def yes(tid, timeout=2.0):
            clock[0] += 2
            return True

        def starts(tid, reason):
            tried.append(tid)
            return h.sup._enforce_settled(tid)
        del tried[:]
        clock[0] += sup_mod.ENFORCE_BUSY_SECS
        with mock.patch.object(h.rec, 'settle', yes), \
                mock.patch.object(h.sup, '_dispatch_phase_locked', starts), \
                mock.patch.object(sup_mod.time, 'monotonic',
                                  lambda: clock[0]):
            cycle()
            # The last pass ended at T-1, so T-2 is the first one now.
            self.assertEqual(tried, ['T-2'])
            # A merge asks twice: its ticket still gets its answer.
            self.assertTrue(h.sup._enforce_settled('T-2'))
            self.assertFalse(h.sup._enforce_settled('T-3'))


#: Design 11.2, the rows that stop everything: name -> how it is broken.
def _broken(h, case):
    sup, rec = h.sup, h.rec
    if case == 'file not trusted':
        sup._deployment = m.BAD
    elif case == 'self-check failed':
        sup._self_check = m.self_check(False)
    elif case == 'no self-check':
        sup._self_check = None
    elif case == 'recorder missing':
        sup._facts = None
    elif case == 'recorder stopped':
        rec.state = 'stopped'
    elif case == 'ledger faulted':
        rec.ledger.fault = 'CHAIN_BROKEN'
    elif case == 'faulted before its first read':
        rec._loaded_once, rec.state = False, 'fault'
    elif case == 'facts not read yet':
        rec._loaded_once = False
    elif case == 'control holds unreadable':
        sup._control_holds.state_refused = 'not json'


ALL_STOPS = ('file not trusted', 'self-check failed', 'no self-check',
             'recorder missing', 'recorder stopped', 'ledger faulted',
             'faulted before its first read', 'facts not read yet',
             'control holds unreadable')


class EverythingStops(_Case):
    """Design 11.2: no worker, no merge, no close by the merge poll."""

    def ready(self, case=None):
        h = self.harness()
        h.begin()
        h.approve()
        h.prefetch()
        # The queue pass, where the ticket would start.
        sup_mod._queue_file_path(h.state_dir).write_text(
            json.dumps({'tid': TID, 'reason': 'dispatched'}) + '\n')
        if case:
            _broken(h, case)
        return h

    def swept(self, h):
        with mock.patch.object(sup_mod._helper, 'run_helper') as ran:
            h.sup._merge_poll_sweep()
        return ran.called

    def merged(self, h):
        """Whether the merge asks anything at all."""
        ctx = h.sup._post_dispatch_ctx(TID, {'log_file': str(h.log)})
        with mock.patch.object(orchestration, 'directive_before_merge') \
                as first, mock.patch.object(
                    orchestration, 'gather_merge_inputs',
                    side_effect=RuntimeError('asked')):
            try:
                result = REAL_MERGE({'kind': 'auto_merge'}, ctx)
            except RuntimeError:
                return True
        self.assertFalse(first.called)
        self.assertEqual(result.code, 'NOT_READY')
        return False

    def pass_(self, h):
        with h.sup._state_lock:
            h.sup._consume_queue_locked()

    def test_nothing_broken_goes_on(self):
        h = self.ready()
        self.assertTrue(self.merged(h))
        self.assertTrue(self.swept(h))
        self.assertTrue(dispatch(h, 'STEP_1'))
        self.assertEqual(len(h.forks), 1)

    def test_each_row(self):
        for case in ALL_STOPS:
            with self.subTest(case=case):
                h = self.ready(case)
                self.pass_(h)
                self.assertEqual(h.queued(), ['dispatched'])
                # A ticket that runs already: its next step.
                self.assertFalse(dispatch(h, 'STEP_4'))
                # And past the pass, at the spawn itself.
                with self.assertRaises(sup_mod.EnforceRefused) as caught:
                    h.sup.spawn_phase(TID, 'STEP_1', str(h.log),
                                      table=h.table)
                self.assertEqual(caught.exception.code, 'NOT_READY')
                with self.assertRaises(sup_mod.EnforceRefused):
                    h.sup.spawn_router_aux(TID, aux_spawn('prescan'),
                                           str(h.log),
                                           aux={'kind': 'prescan'})
                self.assertEqual(h.forks, [])
                self.assertFalse(self.merged(h))
                self.assertFalse(self.swept(h))

    def test_the_gate_waits_for_the_first_read(self):
        """A ledger that faulted before it: the gate answers on today's
        inputs when not managed, and not at all when managed."""
        h = self.harness()
        obs = {'mode': 'auto', 'class': 'simple', 'open_count': 0}
        _broken(h, 'faulted before its first read')
        self.assertEqual(h.rec._gate_now(TID, obs, None), 'hold')
        self.assertFalse(h.rec.faulted_unread())
        h.rec._managed = False
        self.assertIsNone(h.rec._gate_now(TID, obs, None))

    def test_t77_the_disk_is_full_at_an_append(self):
        """Fill the disk, then cause an append: fleetd holds and reports,
        and no worker starts without its record."""
        h = self.ready()
        full = OSError(28, 'No space left on device')
        with mock.patch('fleetd.ledger.os.write', side_effect=full):
            self.pass_(h)
        self.assertEqual(h.forks, [])
        self.assertEqual(h.queued(), ['dispatched'])
        # The first when another record of the ticket waits too.
        self.assertIn(h.waits(), ('FACTS_PENDING', 'SPAWN_NOT_RECORDED'))
        self.assertEqual(h.spawn_records(), [])

    def test_t90_a_torn_last_record(self):
        """Held and reported; the file keeps its bytes."""
        h = self.ready()
        [path] = [p for p in (Path(h.rec.root)).glob('*.jsonl')]
        torn = path.read_bytes() + b'{"seq": 99, "ki'
        path.write_bytes(torn)
        self.pass_(h)
        self.assertEqual(h.forks, [])
        self.assertEqual(path.read_bytes(), torn)
        facts, ledger, _enforcement = h.sup._self_check_managed()
        self.assertEqual(facts, '')
        self.assertNotEqual(ledger, '')
        self.assertFalse(self.merged(h))
        self.assertFalse(self.swept(h))

    def test_t91_enforcement_is_not_complete(self):
        """A managed deployment without the whole of it: the item fails, so
        nothing starts, and no record is written at a lower level."""
        h = self.ready()
        # No server runs here and the workers are fleetd's own children
        # (`test_enforce_check.py` has the whole of it).
        self.assertEqual(h.sup._self_check_managed(), (
            '', '', 'ENFORCEMENT_INCOMPLETE_ROUTES_SPAWNER'))
        _broken(h, 'self-check failed')       # what that item does
        self.pass_(h)
        h.drain()
        self.assertEqual(h.forks, [])
        self.assertEqual({r['assurance'] for r in h.records()},
                         {'enforced'})

    def test_an_unreadable_hold_file_is_not_written_over(self):
        h = self.harness()
        holds = h.sup._control_holds
        path = Path(holds._path)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('not json')
        again = type(holds)(str(h.state_dir), keep_refused=True)
        self.assertTrue(again.state_refused)
        again._dirty = True
        self.assertFalse(again.save())
        self.assertEqual(path.read_text(), 'not json')


class NotManaged(_Case):

    def test_everything_shared_is_as_it_was(self):
        """The list of held starts and its file, the ages of a deferred
        merge, `run_auto_merge`, a parked step: against a recording of the
        version before this slice."""
        want = json.loads((HERE / 'fixtures'
                           / 'enforce-guard-unmanaged.json').read_text())
        got = _unmanaged_guard_trace.trace()
        for key in want:
            self.assertEqual(got[key], want[key], key)
        self.assertEqual(set(got), set(want))

    def test_a_two_user_fleetd_asks_the_recorder_nothing(self):
        """No settle, no record first: its main loop is not slower."""
        h = self.harness(deployment=m.TWO_USER)
        with mock.patch.multiple(
                h.rec, settle=mock.DEFAULT, judge_inputs=mock.DEFAULT,
                record_spawn_now=mock.DEFAULT, open_of=mock.DEFAULT) as asked:
            h.gate(0)
            h.queue()
            h.worker(ct.APPRAISE, 'PASS')
            h.worker(ct.EXEC, 'PASS')
            for name, call in asked.items():
                self.assertFalse(call.called, name)
        self.assertEqual(len(h.forks), 3)
        # Recorded after the fork, as before.
        self.assertEqual([len(records) for _kind, records in h.forks],
                         [0, 1, 2])
        self.assertNotIn('enforce_merge', h.sup._post_dispatch_ctx(
            TID, {'log_file': str(h.log)}))


if __name__ == '__main__':
    unittest.main()
