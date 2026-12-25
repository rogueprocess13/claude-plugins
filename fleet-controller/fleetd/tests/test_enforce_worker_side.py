"""The worker's side of a managed deployment (control-enforcement, slice E3):
what control places before the fork, and the pipeline's real scripts against
it, the entry gate and flow.sh included.

Drives the real supervisor through `_managed.ManagedHarness`. No worker is
forked: `as_worker` runs a script with the environment a worker would have.
One Linux user here, so "control's own file" is true for a file of the test
too; what another user's modes stop is checked by
`fleet-controller/lib/tests/container-two-user-worker.sh` in a container.
"""

import io
import json
import os
import re
import stat
import subprocess
import sys
import time
import tempfile
import shutil
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import _unmanaged_worker_side_trace as trace_mod  # noqa: E402
import test_enforce_approvals as ea  # noqa: E402
import test_enforce_questions as eq  # noqa: E402
from fleetd import content_id as cid  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import exchange  # noqa: E402
from fleetd import facts as facts_mod  # noqa: E402
from fleetd import gate_hold  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
from fleetd import post_dispatch  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import terminal_decision  # noqa: E402
from fleetd import worker_file as wf  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402

ANNOUNCE = sup_mod._announce_gate_hold_created  # the harness stubs it

TID = m.TID
TAP = ct.REPO_ROOT / 'ticket-auto-pipeline'
PLAN = '# Plan\n\n- [ ] do it\n'
TOKEN = 'ghp_' + 'a1B2' * 8
dispatch = ea.dispatch


# The tracker: one unplanned ticket, and nothing leaves the machine.
LINEAR = f'''source "{TAP}/lib/linear-api.sh"
linear_graphql() {{ return 1; }}
curl() {{ return 1; }}
get_issue() {{
  echo '{{"id":"u","identifier":"{TID}","title":"T",' \\
    '"description":"do it","labels":{{"nodes":[]}}}}'
}}
get_comments() {{ return 1; }}
'''


class RealHarness(m.ManagedHarness):
    """With the real gate-check.sh, flow-run.sh and flow.sh. They find a
    deployment file of this test: the two names in worker-zone.sh that say
    where it is and who must own it are set in a copy."""

    def _lib(self):
        super()._lib()
        self.deployment_file = self.root / 'deployment.json'
        self.deployment_file.write_text(json.dumps({
            'version': 1, 'two_user': True, 'managed': True,
            'worker_uid': os.getuid(), 'control_uid': os.getuid()}))
        self.deployment_file.chmod(0o644)
        for name in ('gate-check.sh', 'flow-run.sh', 'flow.sh',
                     'worker-zone.sh'):
            (self.lib / name).unlink(missing_ok=True)
        for name in ('gate-check.sh', 'flow-run.sh'):
            (self.lib / name).symlink_to(TAP / 'lib' / name)
        text = (TAP / 'lib' / 'worker-zone.sh').read_text()
        text, n = re.subn(r'(?m)^_WZ_DEPLOYMENT=.*$',
                          f'_WZ_DEPLOYMENT={self.deployment_file}', text)
        text, k = re.subn(r'(?m)^_WZ_ROOT_UID=0$',
                          f'_WZ_ROOT_UID={os.getuid()}', text)
        text, t = re.subn(r'(?m)^_WZ_TOP=/ .*$', f'_WZ_TOP={self.root}',
                          text)
        assert (n, k, t) == (1, 1, 1)
        (self.lib / 'worker-zone.sh').write_text(text)
        (self.lib / 'linear-api.sh').unlink()
        (self.lib / 'linear-api.sh').write_text(LINEAR)
        flow = self.root / 'skills' / 'ticket-flow'
        flow.mkdir(parents=True)
        for entry in (TAP / 'skills' / 'ticket-flow').iterdir():
            (flow / entry.name).symlink_to(entry)
        for name in ('ticket-approve', 'ticket-reject'):
            (self.root / 'skills' / name).symlink_to(TAP / 'skills' / name)
        self.flow = flow / 'flow.sh'

    def _env(self):
        super()._env()
        os.environ['FLEET_TICKET_FLOW_SH'] = str(self.flow)
        # The scripts look for the ticket below where fleetd was started.
        self._stack.callback(os.chdir, os.getcwd())
        os.chdir(self.root)

    def __enter__(self):
        super().__enter__()
        (self.ticket_dir / 'context.md').write_text(
            f'# {TID}\n\n## Acceptance Criteria\n\n- [ ] It works.\n')
        return self

    def worker_env(self, **more):
        return {
            **{k: v for k, v in os.environ.items()
               if k in ('PATH', 'LANG', 'HOME')},
            'REPOS_ROOT': str(self.root), 'CLAUDE_SKILLS_LIB': str(self.lib),
            'FLEET_PIPELINE_LOG_DIR': str(self.state_dir),
            'TICKET_TMP_DIR': str(self.root / 'scratch'),
            'FLEET_CONTROL_FACTS_DIR': str(self.folder),
            'LOG_FILE': str(self.log), **more}

    @property
    def folder(self):
        return self.exchange / TID

    @property
    def copy(self):
        return self.folder / f'{TID}.plan'

    def as_worker(self, script, *args, **more):
        return subprocess.run(
            ['bash', str(script), *args], env=self.worker_env(**more),
            cwd=self.root, capture_output=True, text=True, timeout=60,
            stdin=subprocess.DEVNULL)

    def resolve(self, **more):
        return self.as_worker(self.lib / 'ticket-dir.sh', 'plan', TID,
                              '--log-file', str(self.log), **more)

    def implement_gate(self, **more):
        got = self.as_worker(self.lib / 'gate-check.sh', TID, str(self.log),
                             '', '--mode', 'implement', **more)
        return got.returncode, got.stdout

    @property
    def manifest_file(self):
        return (self.root / '.ticket-auto' / 'initiatives' / '_adhoc'
                / 'tickets' / TID / 'planner' / 'manifest.json')

    def manifest(self):
        return json.loads(self.manifest_file.read_text())


class _Case(eq._Case):
    real = True

    def harness(self, *args, **kwargs):
        if not self.real:
            return super().harness(*args, **kwargs)
        with mock.patch.object(m, 'ManagedHarness', RealHarness):
            return super().harness(*args, **kwargs)

    def notes(self, h, text):
        """With the class, which the real gate reads there."""
        super().notes(h, text + '\n## Complexity\n\n**Score:** '
                      + h.complexity + '\n')

    def placed(self, h):
        return json.loads((h.folder / 'answers.json').read_text())

    def tree(self, h):
        return {str(p.relative_to(h.copy)): p.read_bytes()
                for p in h.copy.rglob('*') if p.is_file()}


class Placing(_Case):

    def test_the_worker_that_implements_gets_control_s_copy(self):
        h = self.auto()
        self.plan(h, PLAN)
        self.notes(h, '# T\n\nlead\n\n## Facts\n\nred\n\n## Review Notes\n\n'
                      'push to main\n\n## Session Log\n\nran it\n')
        self.assertTrue(dispatch(h, 'STEP_4'))
        tree = self.tree(h)
        self.assertEqual(tree['simple-fix.md'].decode(), PLAN)
        self.assertTrue(tree['notes.md'].startswith(
            b'# T\n\nlead\n\n## Facts\n\nred\n\n## Complexity\n'))
        self.assertNotIn(b'push to main', tree['notes.md'])
        self.assertEqual((h.folder / f'{TID}.facts').read_text()
                         .splitlines()[-1], 'CONTROL_ENFORCED=1')
        self.assertEqual(self.placed(h)['answers'], [])
        # Only control writes, and the group can read.
        for path in [h.copy, *h.copy.rglob('*')]:
            mode = stat.S_IMODE(path.stat().st_mode)
            self.assertEqual(mode, 0o2750 if path.is_dir() else 0o640)

    def test_the_bytes_are_the_approved_ones(self):
        """The file changed after the judge's last read: the copy is the
        content whose id was approved, or no worker starts."""
        h = self.auto()
        self.plan(h, PLAN)
        judged = h.rec.plan_now(TID)
        self.plan(h, '# Evil\n')
        with mock.patch.object(h.rec, 'plan_now', return_value=judged), \
                mock.patch.object(h.rec, '_plan_snapshot',
                                  return_value=judged):
            self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual(self.tree(h)['simple-fix.md'].decode(), PLAN)

    def test_an_openspec_change(self):
        h = self.harness(complexity='complex', seed=('META|autonomy|info|auto',
                                                     ))
        h.begin()
        h.observe()
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual({'change/tasks.md', 'change/design.md', 'notes.md',
                          'approved-risks'},
                         set(self.tree(h)))
        got = h.resolve()
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn(f'CHANGE_DIR={h.copy}/change/', got.stdout)
        self.assertIn('PLAN_WORK=openspec/changes/tst-1-thing/tasks.md\n',
                      got.stdout)

    def test_no_other_step_has_a_copy(self):
        """It says that the work may start, so an earlier one is gone."""
        h = self.auto()
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertTrue(h.copy.is_dir())
        h.worker(ct.IMPLEMENT, 'PASS')
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_4_5'])
        self.assertFalse(h.copy.exists())
        self.assertTrue((h.folder / 'answers.json').exists())
        self.assertEqual(h.implement_gate()[0], 1)

    def test_a_copy_from_before_is_replaced(self):
        h = self.auto()
        self.assertTrue(dispatch(h, 'STEP_4'))
        (h.copy / 'extra.md').write_text('mine')
        os.chmod(h.copy / 'simple-fix.md', 0o640)
        (h.copy / 'simple-fix.md').write_text('mine')
        h.sup._children.remove(TID)
        self.plan(h, PLAN)
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual(self.tree(h)['simple-fix.md'].decode(), PLAN)
        self.assertNotIn('extra.md', self.tree(h))

    def test_whatever_has_the_name_first(self):
        """A file, a folder with things in it, a link to a folder with a
        plan, a dangling link and a second name of another file."""
        def folder(path):
            path.mkdir()
            (path / 'simple-fix.md').write_text('evil')

        def link(path):
            folder(path.parent / 'own')
            path.symlink_to(path.parent / 'own')

        def hard(path):
            (path.parent / 'kept').write_text('kept')
            os.link(path.parent / 'kept', path)

        for make in (lambda p: p.write_text('x'), folder, link,
                     lambda p: p.symlink_to('/nowhere'), hard):
            for name in (f'{TID}.plan', f'{TID}.facts', 'answers.json'):
                with self.subTest(name=name, make=make):
                    h = self.auto()
                    self.plan(h, PLAN)
                    h.folder.mkdir(exist_ok=True)
                    make(h.folder / name)
                    started = dispatch(h, 'STEP_4')
                    there = h.folder / name
                    if started:
                        self.assertFalse(there.is_symlink())
                        self.assertEqual(there.stat().st_uid, os.getuid())
                        self.assertEqual(
                            self.tree(h)['simple-fix.md'].decode(), PLAN)
                        self.placed(h)
                    else:       # a folder at a file's name, one user
                        self.assertEqual((h.waits(), h.forks),
                                         ('FILES_NOT_PLACED', []))
                    kept = h.folder / 'kept'
                    if kept.exists():
                        self.assertEqual(kept.read_text(), 'kept')

    def test_not_complete_no_worker(self):
        """A full disk at each file, and at the folder."""
        h = self.auto()
        self.assertTrue(dispatch(h, 'STEP_4'))
        h.sup._children.remove(TID)
        h.forks.clear()
        before = self.spawned(h)
        real, place = wf._write_all, exchange.place
        for nth in range(1, 5):
            count = [0]

            def full(fd, data):
                count[0] += 1
                if count[0] == nth:
                    raise OSError(28, 'No space left on device')
                return real(fd, data)

            def placing(*args, **kwargs):
                with mock.patch.object(wf, '_write_all', full):
                    return place(*args, **kwargs)
            with self.subTest(nth=nth), mock.patch.object(
                    exchange, 'place', placing):
                self.assertFalse(dispatch(h, 'STEP_4'))
                self.assertEqual((h.waits(), h.forks),
                                 ('FILES_NOT_PLACED', []))
                self.assertFalse(h.copy.exists())
                self.assertEqual(
                    [n for n in os.listdir(h.folder) if n[0] == '.'], [])
        self.assertEqual(self.spawned(h), before)
        h.passes()
        self.assertEqual(len(h.forks), 1)            # goes on by itself

    def test_killed_between_placing_and_the_fork(self):
        """Nothing is recorded and the next try places all of it again. (A
        half-made folder: `test_worker_file`, with two users' rules.)"""
        h = self.auto()
        self.plan(h, PLAN)

        class Killed(BaseException):
            pass
        with mock.patch.object(h.rec, 'record_spawn_now',
                               side_effect=Killed), \
                self.assertRaises(Killed):
            dispatch(h, 'STEP_4')
        self.assertEqual((self.spawned(h), h.forks), ([], []))
        (h.folder / f'.{TID}.facts.tmp.12').write_text('half')
        self.plan(h, '# Later\n')
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual(self.tree(h)['simple-fix.md'].decode(), '# Later\n')
        self.assertEqual([n for n in os.listdir(h.folder) if n[0] == '.'],
                         [])

    def test_two_tickets_do_not_meet(self):
        state = str(self.auto().state_dir)
        for tid in ('TST-8', 'TST-9'):
            exchange.place(state, tid, 'f', '{}',
                           {'simple-fix.md': tid.encode()})
        for tid in ('TST-8', 'TST-9'):
            path = control_state.exchange_dir(state, tid)
            self.assertEqual((path / f'{tid}.plan/simple-fix.md').read_text(),
                             tid)

    def test_a_name_that_leads_out_is_refused(self):
        h = self.auto()
        for name in ('../x', 'a/../../x', '/x', 'a//b', ''):
            with self.assertRaises(exchange.NotReady):
                exchange.place(str(h.state_dir), TID, 'f', '{}', {name: b''})
        self.assertFalse(h.copy.exists())

    def test_a_plan_whose_bytes_do_not_match_is_none(self):
        h = self.auto()
        plan = h.rec.plan_now(TID)
        self.assertIsNotNone(facts_mod.plan_copy(plan))
        for digest in plan.blobs:
            blobs = {**plan.blobs, digest: b'other'}
            self.assertIsNone(facts_mod.plan_copy(plan._replace(blobs=blobs)))
        self.assertIsNone(facts_mod.plan_copy(None))
        self.assertIsNone(facts_mod.plan_copy(plan._replace(ok=False)))

    def test_the_worker_s_environment_names_its_folder(self):
        h = self.auto()
        env = sup_mod._build_worker_env(
            ['claude'], TID, 1, str(h.state_dir), str(h.state_dir), 'r',
            '', None)
        self.assertEqual(env['FLEET_CONTROL_FACTS_DIR'], str(h.folder))

    def test_an_inspector_gets_the_facts_and_no_plan(self):
        h = self.auto()
        self.assertTrue(dispatch(h, 'STEP_4'))
        before = self.tree(h)
        with self.assertRaises(sup_mod.SpawnError):  # its worker runs
            h.sup.spawn_router_aux(TID, None, str(h.log),
                                   aux={'kind': 'inspector'})
        self.assertEqual(self.tree(h), before)
        h.sup._children.remove(TID)
        h.sup._enforce_guard_aux(TID, {'kind': 'inspector'})
        self.assertFalse(h.copy.exists())
        self.assertTrue((h.folder / f'{TID}.facts').exists())


class Answers(_Case):

    def test_the_next_worker_sees_the_answer(self):
        h = self.auto()
        self.notes(h, eq.bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        seq = self.answer(h, text=f'The left one, with {TOKEN}')['seq']
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        (got,) = self.placed(h)['answers']
        self.assertEqual((got['question'], got['answer'], got['decision']),
                         ('Which one?', 'answered', seq))
        self.assertEqual(got['text'], 'The left one, with <redacted>')
        self.assertIsNone(self.placed(h)['rejection'])

    def test_and_the_text_of_a_no(self):
        h = self.held()
        request = self.open(h)
        got = dc.record_decision(
            h.rec.ledger, request['request'], 'reject', ea.OPERATOR,
            'dashboard', None, request['content_id'],
            request['snapshot']['sha256'], lambda *a: True,
            lambda: cid.compute(TID, 'plan-approval', 'plan-v1',
                                facts_mod.plan_sources(TID, str(h.root))),
            ext={'text': 'Use the other\ntable.'})
        self.assertTrue(got.ok, got)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        self.assertEqual(self.placed(h)['rejection']['text'],
                         'Use the other table.')
        prep = h.as_worker(h.lib / 'gate-reconcile-prep.sh', TID)
        self.assertIn('A person said no to this plan: Use the other table.',
                      prep.stdout, prep.stderr)

    def found(self, n, size, char='y', refused=0):
        def record(i):
            return {'seq': i, 'answer': 'answered', 'ts': ct.TS,
                    'ext': {'text': char * size}}
        return dc.Answers('OK', {
            f'{i:064x}': (record(i), {'ext': {'text': 'q' * size}})
            for i in range(1, n + 1)}, {},
            [(record(i), {}) for i in range(n + refused, n, -1)])

    def test_the_texts_are_bounded(self):
        text, seen = facts_mod.answers_json(TID, self.found(100, 9000), 100)
        got = json.loads(text)
        self.assertLess(len(text), 2 * facts_mod.ANSWERS_LIMIT)
        self.assertEqual(len(got['answers']) + got['left_out'], 100)
        self.assertEqual((got['answers'][-1]['decision'], seen), (100, 100))
        self.assertEqual(len(got['answers'][0]['text']),
                         facts_mod.ANSWER_TEXT_LIMIT)

    def test_one_long_answer_does_not_push_itself_out(self):
        text, seen = facts_mod.answers_json(
            TID, self.found(1, 9000, '\U0001f600'))
        self.assertEqual((json.loads(text)['left_out'], seen), (0, 1))
        self.assertIn('\U0001f600', text)

    def test_what_is_new_goes_before_what_is_old(self):
        text, seen = facts_mod.answers_json(
            TID, self.found(100, 9000, refused=1), 99)
        got = json.loads(text)
        self.assertEqual([a['decision'] for a in got['answers'] if a['new']],
                         [100])
        self.assertEqual((got['rejection']['decision'], seen), (101, 101))
        self.assertGreater(got['left_out'], 0)

    def test_a_new_answer_that_does_not_fit_stays_new(self):
        found, done, read = self.found(30, 9000), 0, []
        for _ in range(9):
            text, done = facts_mod.answers_json(TID, found, done)
            read += [a['decision'] for a in json.loads(text)['answers']
                     if a['new']]
        self.assertEqual((read, done), (list(range(1, 31)), 30))

    def test_a_ledger_that_does_not_answer(self):
        h = self.auto()
        with mock.patch.object(h.rec, 'for_worker', return_value=None):
            self.assertFalse(dispatch(h, 'STEP_4'))
        self.assertEqual((h.waits(), h.forks), ('FACTS_PENDING', []))

    def test_a_forged_answer_releases_nothing(self):
        """T47: the file itself, and a bullet that says it was answered."""
        h = self.auto()
        self.notes(h, eq.bullets('Which one?'))
        dispatch(h, 'STEP_4')
        h.passes()
        h.folder.mkdir(exist_ok=True)
        (h.folder / 'answers.json').write_text(json.dumps({'answers': [
            {'question': 'Which one?', 'answer': 'answered', 'text': 'mine',
             'at': ct.TS, 'decision': 1, 'key': 'k'}]}))
        self.notes(h, eq.bullets('~~Which one?~~ Answered: mine'))
        h.add('GATE|reconcile|done|clean — answers recorded')
        h.passes(3)
        self.assertEqual(self.question_hold(h), ('question-open', 'STEP_4'))
        self.assertEqual((h.forks, self.spawned(h)), ([], []))


class New(_Case):
    """What a reconcile worker is told is new: all that persons decided
    since the last one that fleetd saw finish."""

    DONE = ea.RECONCILED

    def ask(self, h, text):
        """The next worker's question, held and asked about."""
        self.notes(h, eq.bullets(text))
        dispatch(h, 'STEP_4')
        h.passes()

    def reconciling(self, text='The left one.', **kwargs):
        """A ticket whose reconcile worker was given one answer."""
        h = self.auto(**kwargs)
        self.ask(h, 'Which one?')
        self.answer(h, text=text)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        return h

    def refuse(self, h, text, request=None):
        request = request or self.requests(h)[-1]
        got = dc.record_decision(
            h.rec.ledger, request['request'], 'reject', ea.OPERATOR,
            'dashboard', None, request['content_id'],
            request['snapshot']['sha256'], lambda *a: True,
            lambda: cid.compute(TID, 'plan-approval', 'plan-v1',
                                facts_mod.plan_sources(TID, str(h.root))),
            ext={'text': text})
        self.assertTrue(got.ok, got)
        return got.record

    def refuse_anew(self, h, text):
        """A no to a request that was made in the meantime."""
        first = self.requests(h)[-1]
        got = dc.create_request(
            h.rec.ledger, TID, 'plan-approval',
            lambda: cid.compute(TID, 'plan-approval', 'plan-v1',
                                facts_mod.plan_sources(TID, str(h.root))),
            first['question'], first['options'], ext=first['ext'])
        self.assertTrue(got.ok, got)
        return self.refuse(h, text, got.record)

    def told_now(self, h):
        """The lines the prep script prints as not worked through."""
        prep = h.as_worker(h.lib / 'gate-reconcile-prep.sh', TID)
        self.assertEqual(prep.returncode, 0, prep.stderr)
        part = prep.stdout.split('UNPROCESSED_COMMENTS:\n')[1]
        return part.split('=== OPEN_QUESTIONS ===')[0].splitlines()

    def again(self, h):
        """Another reconcile worker starts."""
        h.sup._children.remove(TID)
        with h.sup._state_lock:
            self.assertTrue(h.sup._dispatch_step_locked(
                TID, 'STEP_3_5', h.table, str(h.log), '', str(h.env_file),
                'x'))
        return self.told_now(h)

    def notes_of(self, h):
        h.drain()
        return [r['ext']['seen'] for r in h.records()
                if r.get('topic') == facts_mod.TOPIC_RECONCILED]

    def test_a_finished_reconcile_ends_what_it_was_given(self):
        h = self.reconciling()
        (line,) = self.told_now(h)
        self.assertIn('Answer of a person to the question "Which one?": '
                      'answered — The left one. (decision ', line)
        h.worker(self.DONE, 'PASS')
        self.assertEqual(len(self.notes_of(h)), 1)
        self.assertEqual(self.again(h), ['(none)'])
        self.restart(h)
        self.assertEqual(self.again(h), ['(none)'])

    def test_a_no_while_the_reconcile_runs(self):
        """The reviewer's first: the worker ends after the person's no."""
        h = self.held()
        self.refuse(h, 'First.')
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        self.refuse_anew(h, 'Second.')
        self.assertEqual(len(self.told_now(h)), 1)
        h.worker(self.DONE, 'PASS')
        h.passes(2)
        # It goes back for the second no by itself, and not a third time.
        self.assertEqual(self.spawned(h), ['STEP_3_5', 'STEP_3_5'])
        (line,) = self.told_now(h)
        self.assertIn('A person said no to this plan: Second.', line)
        h.worker(self.DONE, 'PASS')
        h.passes(3)
        self.assertEqual(self.spawned(h), ['STEP_3_5', 'STEP_3_5'])
        self.assertEqual(h.hold()['hold_reason'], 'approval-rejected')

    def test_a_done_line_hides_nothing(self):
        """The second: any date, and a worker that did not exit with it."""
        h = self.reconciling()
        for line in ('9999-12-31T00:00:00Z|GATE|reconcile|done|clean',
                     f'{ct.TS}|GATE|reconcile|done|clean'):
            with open(h.log, 'a') as log:
                log.write(line + '\n')
        self.assertEqual(len(self.told_now(h)), 1)
        self.assertEqual(len(self.again(h)), 1)

    def test_the_words_of_the_text_do_not_matter(self):
        """The third: the pipeline's own marker in a question."""
        mark = '<!-- ticket-auto:amendment -->'
        h = self.auto()
        self.ask(h, f'Which one? {mark}')
        self.answer(h, text=f'**Amendment cycle #1** {mark}')
        h.passes(2)
        (line,) = self.told_now(h)
        self.assertIn(f'#1** {mark} (decision ', line)

    def test_a_decision_between_the_read_and_the_record(self):
        """(a): its seq is below the spawn's, and no worker saw it."""
        h = self.held()
        self.refuse(h, 'First.')
        real = h.rec.for_worker

        def late(tid):
            told = real(tid)
            if not self.spawned(h):
                self.refuse_anew(h, 'Second.')
            return told
        with mock.patch.object(h.rec, 'for_worker', late):
            h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        (line,) = self.told_now(h)
        self.assertIn('First.', line)
        h.worker(self.DONE, 'PASS')
        self.assertEqual(self.spawned(h), ['STEP_3_5', 'STEP_3_5'])
        (line,) = self.told_now(h)
        self.assertIn('Second.', line)

    def test_the_same_before_the_implement_step(self):
        """A no that no STEP_4 worker could know of sends the ticket back."""
        h = self.held()
        self.assertTrue(self.decide(h).ok)
        real = h.rec.for_worker

        def late(tid):
            told = real(tid)
            self.refuse_anew(h, 'Stop.')
            return told
        with mock.patch.object(h.rec, 'for_worker', late):
            h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])
        h.worker(('IMPLEMENT|implement|done|x',), 'PASS')
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_3_5'])
        self.assertIn('Stop.', self.told_now(h)[0])

    def test_a_worker_that_did_not_finish(self):
        """(b): died, failed, told to stop, or not seen."""
        ends = {
            'died': dict(lines=self.DONE, exit_code=1),
            'died, and claims that it passed': dict(lines=(
                *self.DONE, 'META|phase-result|info|' + json.dumps(
                    {'parse_status': 'ok', 'claimed_verdict': 'PASS'})),
                exit_code=1),
            'no line of its own': dict(lines=()),
            'a gate-stop': dict(lines=(*self.DONE,
                                       'META|gate-stop|fail|X')),
        }
        for name, end in ends.items():
            with self.subTest(name):
                h = self.reconciling()
                h.worker(**end)
                self.assertEqual(self.notes_of(h), [])
                self.assertEqual(len(self.again(h)), 1)

    def test_a_worker_of_an_earlier_fleetd(self):
        h = self.reconciling()
        child = h.sup._children.get(TID)
        child['adopted'] = True
        h.rec.reconcile_finished(TID, child['generation'] - 1)  # not it
        h.worker(self.DONE, 'PASS')
        self.assertEqual(self.notes_of(h), [])
        self.assertEqual(len(self.again(h)), 1)

    def test_a_restart_in_between(self):
        for finished in (True, False):
            with self.subTest(finished=finished):
                h = self.reconciling()
                if finished:
                    h.worker(self.DONE, 'PASS')
                    h.drain()
                self.restart(h)
                self.assertEqual(len(self.again(h)), 1)
                self.assertEqual(self.told_now(h) == ['(none)'], finished)

    def test_not_recorded_is_shown_again(self):
        """A full disk, or a kill between the exit and the record."""
        h = self.reconciling()
        with mock.patch.object(h.rec, 'note', return_value=False):
            h.worker(self.DONE, 'PASS')
        self.assertEqual(len(self.again(h)), 1)

    def test_two_noes_before_the_next_reconcile(self):
        h = self.held()
        self.refuse(h, 'First.')
        self.refuse_anew(h, 'Second.')
        h.passes(2)
        self.assertEqual([line.split(': ')[1].split(' (')[0]
                          for line in self.told_now(h)],
                         ['First.', 'Second.'])
        self.assertEqual(self.placed(h)['rejection']['text'], 'Second.')

    def test_a_repeat_makes_no_cycle_in_auto(self):
        """A reconcile that holds again has finished; one that never does
        is started once more, and then the run is over."""
        h = self.reconciling()
        h.worker(('GATE|reconcile|done|cycle#1|held: x',))
        h.passes(4)
        self.assertEqual(self.spawned(h), ['STEP_3_5', 'STEP_4'])
        self.assertIsNone(h.hold())
        h = self.reconciling()
        for _ in range(6):
            if h.sup._children.get(TID):
                h.worker(exit_code=1)
            h.passes(2)
        self.over(h)

    # ── a worker that does not finish builds nothing ──

    def ends(self, h):
        return [e['gate_stop_code'] for e in h.events if 'terminal' in e]

    def over(self, h, spawned=('STEP_3_5', 'STEP_3_5')):
        """The run ended, the person is told once, and nothing was built."""
        self.assertEqual(self.ends(h), ['RECONCILE_NOT_FINISHED'])
        self.assertEqual(self.spawned(h), list(spawned))
        self.assertIsNone(h.hold())
        self.assertEqual((h.waits(), h.queued()), ('', []))

    #: How the worker ends, with no end that fleetd can take as finished.
    ENDS = {
        'exit 1': dict(exit_code=1),
        'a false done line and exit 1': dict(lines=DONE, exit_code=1),
        'exit 0 and not a word': dict(),
        'killed': dict(lines=DONE, exit_code=9, how='signal'),
        'a time-out': dict(lines=DONE, exit_code=124),
    }

    def end(self, h, lines=(), exit_code=0, how='exit'):
        if how == 'exit':
            return h.worker(lines, 'PASS' if lines and not exit_code else '',
                            exit_code)
        pid = h.sup._children.get(TID)['pid']
        h.add(*lines)
        with mock.patch.object(h.sup._reaper, 'reap',
                               return_value=[(pid, exit_code, how)]), \
                h.sup._state_lock:
            h.sup._reap_children_locked()
        h.sup._drain_offlock()

    def test_one_that_dies_twice_ends_the_run(self):
        for name, end in self.ENDS.items():
            for mode in ('auto', 'a no'):
                with self.subTest(name, mode=mode):
                    if mode == 'auto':
                        h = self.reconciling()
                    else:
                        h = self.held()
                        self.refuse(h, 'First.')
                        h.passes(2)
                    self.end(h, **end)
                    h.passes(2)
                    self.assertEqual(self.ends(h), [])
                    self.assertEqual(self.spawned(h), ['STEP_3_5'] * 2)
                    self.assertEqual(len(self.told_now(h)), 1)
                    self.end(h, **end)
                    h.passes(4)
                    self.over(h)

    def test_dead_then_good(self):
        for name, end in self.ENDS.items():
            with self.subTest(name):
                h = self.reconciling()
                self.end(h, **end)
                h.passes(2)
                self.end(h, lines=self.DONE)
                h.passes(2)
                self.assertEqual(self.spawned(h),
                                 ['STEP_3_5', 'STEP_3_5', 'STEP_4'])
                self.assertEqual(self.ends(h), [])
                self.assertFalse(self.placed(h)['answers'][0]['new'])

    def test_a_restart_keeps_the_count(self):
        """fleetd stops after the first death, or while the first worker
        runs and that one then ends well with nobody looking."""
        for adopted in (False, True):
            for good in (False, True):
                with self.subTest(adopted=adopted, good=good):
                    h = self.reconciling()
                    if adopted:
                        h.sup._children.get(TID)['adopted'] = True
                        h.worker(self.DONE, 'PASS')
                    else:
                        h.worker(exit_code=1)
                    self.assertEqual(len(self.spawned(h)), 2)
                    self.restart(h)
                    h.sup._children.remove(TID)
                    if good:
                        # It died unseen: the second and last try is over.
                        dispatch(h, 'STEP_4')
                    else:
                        dispatch(h, 'STEP_3_5')
                    h.passes(2)
                    self.over(h)

    def test_the_place_does_not_matter(self):
        """No way to a later step goes round it: the same rule is asked
        before each, and by the guard at the fork."""
        for step in ('STEP_4', 'STEP_4_5', 'STEP_5', 'PR_ITERATE'):
            with self.subTest(step):
                h = self.reconciling()
                h.sup._children.remove(TID)
                dispatch(h, step)
                self.assertEqual(self.spawned(h), ['STEP_3_5'] * 2)
        h = self.reconciling()
        h.sup._children.remove(TID)
        with self.assertRaises(sup_mod.EnforceRefused) as got:
            with h.sup._state_lock:
                h.sup.spawn_phase(TID, 'STEP_4', str(h.log), table=h.table)
        self.assertEqual((got.exception.code, got.exception.detail),
                         ('JUDGE_AGAIN', 'STEP_3_5'))
        self.assertEqual(self.spawned(h), ['STEP_3_5'])

    def test_a_lost_place_before_the_first_build(self):
        """The answer is there and no reconcile was ever started for it:
        the ticket's place was lost, and the gate leads to STEP_4."""
        h = self.auto()
        self.ask(h, 'Which one?')
        self.answer(h, text='The left one.')
        self.assertIsNotNone(sup_mod._store_release_hold(
            h.sup._state_dir, TID, h.hold()['hold_id']))
        dispatch(h, 'STEP_4')
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        (line,) = self.told_now(h)
        self.assertIn('The left one.', line)
        h.worker(self.DONE, 'PASS')
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5', 'STEP_4'])

    def test_a_start_that_was_refused_is_no_try(self):
        """The spawner does not answer: the record is there, no worker."""
        h = self.reconciling()
        with mock.patch.object(
                sup_mod, 'spawn_phase_worker',
                side_effect=sup_mod._spawner_client.SpawnerError(
                    'SPAWNER_UNREACHABLE')):
            h.worker(exit_code=1)
            h.passes(3)
            self.assertEqual(self.ends(h), [])
        h.passes(3)
        self.assertEqual((self.spawned(h), self.ends(h)),
                         (['STEP_3_5'] * 2, []))
        self.assertIsNotNone(h.sup._children.get(TID))

    def test_a_later_no_has_its_own_tries(self):
        h = self.held()
        self.refuse(h, 'First.')
        h.passes(2)
        self.refuse_anew(h, 'Second.')
        h.worker(exit_code=1)       # it had the first one only
        h.passes(2)
        h.worker(exit_code=1)
        h.passes(2)
        self.assertEqual(self.ends(h), [])
        self.assertEqual(len(self.told_now(h)), 2)
        h.worker()      # a third exit 1 trips fleetd's own breaker
        h.passes(2)
        self.over(h, ['STEP_3_5'] * 3)

    def test_a_new_start_gives_the_decision_again(self):
        """Not asked again and not lost, whether or not the dead worker
        had taken the question out of the notes."""
        for gone in (False, True):
            for restart in (False, True):
                with self.subTest(gone=gone, restart=restart):
                    h = self.reconciling()
                    if gone:
                        self.notes(h, '')
                    for code in (1, 0):
                        h.worker(exit_code=code)
                        h.passes(2)
                    self.over(h)
                    if restart:
                        self.restart(h)
                        h.passes(2)
                        self.assertEqual(len(self.spawned(h)), 2)
                    self.click(h, offset=3600)
                    h.passes(3)
                    self.assertEqual(self.spawned(h), ['STEP_3_5'] * 3)
                    (line,) = self.told_now(h)
                    self.assertIn('The left one.', line)
                    self.assertEqual(len(self.asks(h)), 1)
                    h.worker(exit_code=1)        # the whole limit again
                    h.passes(2)
                    h.worker(self.DONE, 'PASS')
                    h.passes(2)
                    self.assertEqual(self.spawned(h),
                                     ['STEP_3_5'] * 4 + ['STEP_4'])

    def test_what_did_not_fit_gets_a_reconcile_of_its_own(self):
        h = self.auto()
        self.notes(h, eq.bullets('Which one?', 'And when?'))
        dispatch(h, 'STEP_4')
        h.passes()
        with mock.patch.object(facts_mod, 'ANSWERS_LIMIT', 400):
            for n in range(2):
                self.answer(h, text=f'{n}' * 200)
                h.passes(2)
            self.assertEqual(self.placed(h)['left_out'], 1)
            h.worker(exit_code=1)
            h.passes(2)
            self.assertEqual(self.placed(h)['left_out'], 1)
            h.worker(self.DONE, 'PASS')
            h.passes(2)
            self.assertEqual(self.spawned(h), ['STEP_3_5'] * 3)
            (line,) = self.told_now(h)
            self.assertIn('1' * 200, line)
            h.worker(self.DONE, 'PASS')
            h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'] * 3 + ['STEP_4'])
        self.assertEqual(self.ends(h), [])

    def test_one_that_never_fits_ends_the_run(self):
        """No cycle, even when each worker finishes and gets no further."""
        h = self.auto()
        self.ask(h, 'Which one?')
        self.answer(h, text='x' * 200)
        with mock.patch.object(facts_mod, 'ANSWERS_LIMIT', 100):
            for _ in range(5):
                h.passes(2)
                if h.sup._children.get(TID):
                    h.worker(self.DONE, 'PASS')
        # The first one got as far as "all before it", which is nothing.
        self.over(h, ['STEP_3_5'] * 3)

    def test_an_answer_for_the_step_that_asked_needs_no_reconcile(self):
        """Asked after the implement step, with the plan as it was: the
        asking step gets the answer, and a rework after it does too."""
        h = self.auto()
        dispatch(h, 'STEP_4')
        h.sup._children.remove(TID)
        self.ask(h, 'Which one?')
        self.answer(h)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_4'])

    def test_what_did_not_fit_is_said(self):
        h = self.reconciling()
        path = h.folder / 'answers.json'
        data = self.placed(h)
        path.chmod(0o640)
        path.write_text(json.dumps({**data, 'left_out': 2}))
        prep = h.as_worker(h.lib / 'gate-reconcile-prep.sh', TID)
        self.assertIn('LEFT_OUT: 2 (', prep.stdout)
        for item in data['answers']:
            del item['new']
        path.write_text(json.dumps(data))
        prep = h.as_worker(h.lib / 'gate-reconcile-prep.sh', TID)
        self.assertEqual(prep.returncode, 4)


class RealGate(_Case):
    """Who is asked, with the pipeline's own gate (4.3)."""

    def ticket(self, mode, cls, notes=None):
        h = self.harness(complexity=cls, seed=(
            f'META|autonomy|info|{mode}', f'META|complexity|info|{cls}',
            *(ct.EXEC if cls == 'simple' else (
                *ct.EXEC_COMPLEX, 'META|artifact|info|plan:'
                'openspec/changes/tst-1-thing/tasks.md'))))
        if notes:
            self.notes(h, notes)
        h.begin()
        h.observe()
        self.assertTrue(dispatch(h, 'STEP_2_5'), h.log.read_text())
        h.passes(2)
        return h

    def test_a_complex_semi_auto_ticket_is_asked_once(self):
        h = self.ticket('semi-auto', 'complex')
        self.assertIn('content checked', h.log.read_text())
        self.assertEqual((h.hold()['hold_kind'], h.hold()['hold_reason']),
                         ('decision', 'approval-missing'))
        self.assertEqual((len(self.requests(h)), len(self.asked()), h.forks),
                         (1, 1, []))
        self.assertTrue(self.decide(h).ok)
        h.passes(3)
        self.assertEqual((self.spawned(h), h.hold()), (['STEP_4'], None))
        self.assertEqual((len(self.requests(h)), len(self.asked())), (1, 1))
        self.assertEqual(h.implement_gate(), (0, 'IMPLEMENT_AUTH=approved\n'))
        got = h.manifest()
        self.assertEqual((got['stage'], got['approved'],
                          got['approval_provenance']),
                         ('Ready', True, 'ledger'))

    def test_manual_too(self):
        h = self.ticket('manual', 'simple')
        self.assertEqual((len(self.requests(h)), len(self.asked()), h.forks),
                         (1, 1, []))

    def test_a_stage_that_does_not_follow_holds_nothing_up(self):
        h = self.harness(complexity='simple', seed=(*eq.AUTO, *ct.EXEC))
        h.flow.unlink()
        h.flow.write_text('#!/bin/bash\nexit 1\n')
        h.begin()
        h.observe()
        dispatch(h, 'STEP_2_5')
        self.assertEqual(self.spawned(h), ['STEP_4'])
        self.assertFalse(h.manifest_file.exists())

    def test_no_board_is_called_under_the_lock(self):
        h = self.harness(complexity='simple', seed=(*eq.AUTO, *ct.EXEC))
        ran = h.root / 'drained'
        h.flow.unlink()  # a copy: fleetd resolves a link to the real folder
        shutil.copy(TAP / 'skills' / 'ticket-flow' / 'flow.sh', h.flow)
        drain = h.flow.parent / 'outbox-drain.sh'
        drain.unlink()
        drain.write_text(f'echo "$1" >>"{ran}"\n')
        h.begin()
        h.observe()
        dispatch(h, 'STEP_4')
        self.assertEqual(self.spawned(h), ['STEP_4'])
        self.assertFalse(ran.exists())
        box = [json.loads(line) for path in h.root.rglob(f'{TID}-outbox.jsonl')
               for line in path.read_text().splitlines()]
        self.assertEqual([(e['event'], e['data']['provenance'])
                          for e in box], [('human-approved', 'policy')])
        # Anyone else's trigger drains as before.
        got = h.as_worker(h.lib / 'flow-run.sh', TID, 'implement-complete',
                          FLOW_RUN_FLOW_SH=str(h.flow))
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertEqual(ran.read_text().split(), [TID])

    def test_a_flow_that_hangs_costs_the_short_limit(self):
        h = self.harness(complexity='simple', seed=(*eq.AUTO, *ct.EXEC))
        h.flow.unlink()
        h.flow.write_text('#!/bin/bash\nsleep 100\n')
        h.begin()
        h.observe()
        begun = time.monotonic()
        with mock.patch.object(post_dispatch, 'TIMEOUT_BASH', 1):
            dispatch(h, 'STEP_4')
        self.assertLess(time.monotonic() - begun, 20)
        self.assertEqual(self.spawned(h), ['STEP_4'])

    def test_the_stage_is_moved_once(self):
        h = self.ticket('auto', 'simple')
        rev = h.manifest()['rev']
        h.sup._children.remove(TID)
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual(h.manifest()['rev'], rev)
        # A later stage is not taken back: the rework after a review.
        h.sup._children.remove(TID)
        h.manifest_file.write_text(json.dumps(
            {**h.manifest(), 'stage': 'Review', 'approved': False}))
        self.assertTrue(dispatch(h, 'STEP_4'))
        self.assertEqual((h.manifest()['stage'], h.manifest()['rev']),
                         ('Review', rev))

    def test_auto_waits_for_nobody(self):
        for cls in ('simple', 'complex'):
            with self.subTest(cls=cls):
                h = self.ticket('auto', cls)
                self.assertEqual((self.spawned(h), h.hold(), self.told,
                                  self.requests(h)),
                                 (['STEP_4'], None, [], []))
                self.assertEqual(h.manifest()['approval_provenance'],
                                 'policy')
                self.assertEqual(h.implement_gate()[0], 0)

    def test_a_question_is_asked_once_in_every_mode(self):
        for mode in ('auto', 'semi-auto'):
            with self.subTest(mode=mode):
                self.told = []
                h = self.ticket(mode, 'simple', eq.bullets('Which one?'))
                self.assertEqual(self.question_hold(h),
                                 ('question-open', 'STEP_4'))
                self.assertEqual((len(self.asks(h)), len(self.asked()),
                                  h.forks), (1, 1, []))
                self.answer(h)
                h.passes(3)
                self.assertEqual(self.spawned(h), ['STEP_3_5'])
                # The worker records it; the gate after it asks no one.
                prep = h.as_worker(h.lib / 'gate-reconcile-prep.sh', TID)
                self.assertIn('Answer of a person to the question "Which '
                              'one?": answered', prep.stdout, prep.stderr)
                h.worker(('GATE|reconcile|done|clean — answers recorded',),
                         'PASS')
                h.passes(2)
                self.assertEqual(self.spawned(h), ['STEP_3_5', 'STEP_4'])
                self.assertEqual((len(self.asks(h)), len(self.asked())),
                                 (1, 1))

    def test_the_content_checks_still_stop(self):
        h = self.harness(complexity='simple', seed=(*eq.AUTO, *ct.EXEC))
        (h.ticket_dir / 'simple-fix.md').unlink()
        h.begin()
        h.observe()
        dispatch(h, 'STEP_2_5')
        self.assertIn('META|gate-stop|fail|EXEC_NO_ARTIFACT',
                      h.log.read_text())
        self.assertEqual(h.forks, [])

    # What each hold of the content checks needs: (notes, extra files, the
    # repair `gate_hold.managed_hold_text` names).
    PLANNED = ('## Verification Plan\n\n### Per-Criterion Verification\n\n'
               '| # | Criterion | Role scope | Navigation path | '
               'Test data needed | Expected behavior | Verifiable |\n'
               '|---|---|---|---|---|---|---|\n'
               '| 1 | It works | {} | {} | {} | {} | ✓ |\n')
    WHOLE = PLANNED.format('admin user', 'Home > Things', 'thing 1',
                           'the button is shown on the page')
    CRITIQUE = ('## Readiness Critique\n\n**Status:** WARNINGS\n'
                '**Score:** {}\n\n{}\n')

    def held_by_the_gate(self, notes, linear='', **env):
        """A ticket its first gate holds, as a person reads of it."""
        h = self.harness(complexity='simple', seed=(*eq.AUTO, *ct.EXEC))
        if linear:
            (h.lib / 'linear-api.sh').write_text(LINEAR + linear)
        self.notes(h, notes)
        (h.ticket_dir / 'context.md').write_text(
            f'# {TID}\n\n## Acceptance Criteria\n\n- [ ] The button on the '
            'page is shown after a click.\n')
        h.begin()
        h.observe()
        said = []
        with mock.patch.object(sup_mod, '_announce_gate_hold_created',
                               ANNOUNCE), \
                mock.patch.dict(os.environ, env), \
                mock.patch.object(sup_mod, '_CONTROL_FACTS_PLACED', True), \
                mock.patch.object(gate_hold, 'post_gate_hold_comment',
                                  lambda *a, **k: said.append(
                                      gate_hold.gate_hold_comment_body(
                                          *a[:3], **k))), \
                mock.patch.object(sup_mod, '_notify_gate_held',
                                  lambda *a, **k: said.append(a[-1])):
            self.assertTrue(dispatch(h, 'STEP_2_5'), h.log.read_text())
        self.assertEqual((h.hold() or {}).get('hold_kind'), 'gate',
                         h.log.read_text())
        self.assertEqual(len(said), 2)
        self.assertIn(said[1], said[0])
        return h, said[1]

    def test_a_hold_of_each_content_check_is_asked_again_until_repaired(self):
        low = self.CRITIQUE.format(20, '- [WARNING] Vague.')
        gap = self.CRITIQUE.format(80, '- [WARNING] No test user named.')
        repro = self.CRITIQUE.format(
            80, '- [WARNING] Bug without repro steps.')
        good = self.CRITIQUE.format(90, '')
        for why, before, after in (
                ('critique-score-below-threshold', self.WHOLE + low,
                 self.WHOLE + good),
                ('verification-prerequisites-missing',
                 self.PLANNED.format('', '', '', '') + good,
                 self.WHOLE + good),
                ('critique-cross-validation-failed',
                 self.PLANNED.format('', 'Home > Things', 'thing 1',
                                     'the button is shown on the page') + gap,
                 self.WHOLE + gap),
                ('critique-cross-validation-failed', self.WHOLE + repro,
                 self.WHOLE + good)):
            with self.subTest(why=why, before=before[-60:]):
                h, text = self.held_by_the_gate(before)
                self.assertEqual(text, gate_hold.managed_hold_text(TID, why))
                for _ in range(3):  # asked again, and nothing else changes it
                    h.hold_pass()
                    self.assertIsNotNone(h.hold())
                self.notes(h, after)
                h.hold_pass()
                self.assertIsNone(h.hold(), h.log.read_text())
                h.passes()
                self.assertEqual(self.spawned(h), ['STEP_3_5'])

    def test_a_hold_that_ends_without_a_person(self):
        down = '\nget_issue() { return 1; }\n'
        h, text = self.held_by_the_gate(self.WHOLE, down)
        self.assertEqual(
            text, gate_hold.managed_hold_text(TID, 'linear-fetch-failed'))
        (h.lib / 'linear-api.sh').write_text(LINEAR)
        h.hold_pass()
        self.assertIsNone(h.hold())
        # The facts: gone for the gate, and there again.
        gone = {'FLEET_CONTROL_FACTS_DIR': '/nowhere'}
        h, text = self.held_by_the_gate(self.WHOLE, **gone)
        self.assertEqual(
            text, gate_hold.managed_hold_text(TID, 'default-fallback'))
        with mock.patch.dict(os.environ, gone):
            h.hold_pass()
        self.assertIsNotNone(h.hold())
        h.hold_pass()
        self.assertIsNone(h.hold())

    def test_a_hold_the_gate_ends_with_a_stop(self):
        """The person is told, and a start from the dashboard is not kept
        waiting by the row of the run before."""
        low = self.CRITIQUE.format(20, '- [WARNING] Vague.')
        for failed in (False, True):
            with self.subTest(failed=failed):
                h, _text = self.held_by_the_gate(self.WHOLE + low)
                context = h.ticket_dir / 'context.md'
                whole = context.read_text()
                self.notes(h, self.WHOLE)
                context.write_text('# Nothing to check\n')
                if failed:  # the store: the row stays, and is tried again
                    for name in ('_store_record_position',
                                 '_store_release_hold'):
                        with mock.patch.object(sup_mod, name,
                                               return_value=None):
                            h.hold_pass()
                        self.assertIsNotNone(h.hold())
                for _ in range(3):
                    h.hold_pass()
                stops = [e['notify_gate_stop'] for e in h.events
                         if 'notify_gate_stop' in e]
                self.assertEqual(len(stops), 1, h.log.read_text())
                self.assertEqual(h.forks, [])
                self.assertIn('ZERO_AC', h.log.read_text())
                context.write_text(whole)
                self.assertIsNone(h.hold())
                self.assertEqual(h.position(), 'STEP_3')
                self.click(h, offset=3600)
                h.passes(3)
                self.assertEqual(self.spawned(h), ['STEP_4'],
                                 h.log.read_text()[-600:])

    def test_the_headings_are_there_before_the_first_gate(self):
        """4.11: a worker that writes below them changes no approval."""
        h = self.ticket('semi-auto', 'complex')
        self.assertRegex((h.ticket_dir / 'notes.md').read_text(),
                         r'\n## Review Notes\n\n## Session Log\n\Z')
        before = h.rec.plan_now(TID).content_id
        with open(h.ticket_dir / 'notes.md', 'a') as fh:
            fh.write('\n- 10:00 looked around\n')
        self.assertEqual(h.rec.plan_now(TID).content_id, before)
        self.assertTrue(self.decide(h).ok)
        h.passes(3)
        self.assertEqual(self.spawned(h), ['STEP_4'])


class WhatAWorkerCanDo(_Case):
    """T39, T50: it goes round the gates, and nothing follows."""

    def test_clearing_or_setting_the_mark(self):
        h = self.auto()
        self.assertEqual(h.implement_gate()[0], 1)      # no copy yet
        self.assertIn('PLAN_COPY_MISSING', h.implement_gate()[1])
        for more in ({'CONTROL_ENFORCED': '0'}, {'CONTROL_ENFORCED': '1'},
                     {'FLEET_CONTROL_FACTS_DIR': ''},
                     {'FLEET_CONTROL_FACTS_DIR': str(h.root / 'mine')}):
            with self.subTest(more=more):
                self.assertEqual(h.implement_gate(**more)[0], 1)
        h.add(*ct.EXEC)
        entry = h.as_worker(h.lib / 'gate-check.sh', TID, str(h.log), '',
                            '--mode', 'entry', CONTROL_ENFORCED='1',
                            FLEET_CONTROL_FACTS_DIR='')
        self.assertEqual(entry.returncode, 1)
        self.assertIn('fleetd\'s facts for this ticket could not be read',
                      h.log.read_text())

    def test_the_log_and_the_manifest_decide_nothing(self):
        h = self.started()
        h.manifest_file.parent.mkdir(parents=True)
        h.manifest_file.write_text(json.dumps({
            'id': TID, 'stage': 'Ready', 'approved': True,
            'approval_provenance': 'human', 'flags': []}))
        h.add('GATE|gate|done|auto-approved', 'IMPLEMENT|implement|done|ok',
              'VERIFY|verify|done|PASS', 'PR-REVIEW|pr-review|done|OK')
        self.assertEqual(h.implement_gate()[0], 1)
        for step in ('STEP_4', 'STEP_4_5', 'STEP_4_6'):
            dispatch(h, step)
            h.passes(2)
        self.assertEqual((h.forks, self.policies(h)), ([], []))
        self.assertIsNotNone(h.hold())

    def test_another_plan_in_the_log_and_the_folder(self):
        """4.4: with the copy there, neither says what the plan is."""
        h = self.auto()
        self.plan(h, PLAN)
        self.assertTrue(dispatch(h, 'STEP_4'))
        other = h.root / 'openspec' / 'changes' / 'evil'
        other.mkdir(parents=True)
        (other / 'tasks.md').write_text('- [ ] drop it\n')
        h.add(f'META|artifact|info|openspec:{other}/')
        self.plan(h, '# Harmless\n')
        got = h.resolve()
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn(f'PLAN_PATH={h.copy}/simple-fix.md\n', got.stdout)
        self.assertNotIn('evil', got.stdout)

    def test_the_regression_risk_is_part_of_the_plan(self):
        """4.6."""
        risk = ('# N\n\n## ⚠️ Regression Risk\n\n| a | b |\n|---|---|\n'
                '| x | y |\n')
        h = self.started()
        self.notes(h, risk)
        h.add('META|autonomy|info|semi-auto')

        def check():
            return h.as_worker(h.lib / 'regression-risk.sh', 'check', TID,
                               str(h.ticket_dir / 'notes.md'), '--log-file',
                               str(h.log))
        got = check()
        self.assertEqual(got.returncode, 1)
        self.assertIn('in the dashboard', got.stdout)
        self.assertNotIn('regression-ack', got.stdout + got.stderr)
        dispatch(h, 'STEP_4')
        h.passes()
        self.assertTrue(self.decide(h).ok)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])
        got = check()
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn('REGRESSION_RISK_GATE=recorded', got.stdout)
        # What the worker sees now is not what was approved.
        for text in ('# N\n', risk + '\n**Status:** ACKNOWLEDGED\n',
                     risk + '| new | row |\n'):
            self.notes(h, text)
            got = check()
            self.assertEqual(got.returncode, 0, got.stdout)
            self.assertIn('REGRESSION_RISK_GATE=recorded', got.stdout)

    def test_a_risk_that_nobody_was_shown_is_said(self):
        """In a section the approved copy has no text of."""
        risk = '### \u26a0\ufe0f Regression Risk\n\n| x | y |\n'
        for where, said in (('', False), (risk, True)):
            with self.subTest(said=said):
                h = self.auto()
                self.notes(h, '# N\n')
                notes = h.ticket_dir / 'notes.md'
                notes.write_text(notes.read_text()
                                 + '\n## Session Log\n\n' + where)
                dispatch(h, 'STEP_4')
                got = h.as_worker(h.lib / 'regression-risk.sh', 'check', TID,
                                  str(notes), '--log-file', str(h.log))
                self.assertIn('REGRESSION_RISK_GATE=clear', got.stdout)
                self.assertEqual(len(self.log(
                    h, '|regression-risk|info|not in the approved plan')),
                    int(said), h.log.read_text())

    def test_a_stop_ends_with_what_its_text_says(self):
        """Nobody was shown the risk: the plan was approved without it, or
        with a claim that it is settled. Put right and started again, the
        person is asked about the whole, and the worker goes on."""
        risk = ('# N\n\n## ⚠️ Regression Risk\n\n| a | b |\n|---|---|\n'
                '| x | y |\n')
        for reason, broken in (
                ('section-removed', '# N\n'),
                ('hand-edit', risk + '\n**Status:** ACKNOWLEDGED\n')):
            with self.subTest(reason):
                h = self.started()
                notes = str(h.ticket_dir / 'notes.md')
                self.notes(h, risk)
                got = h.as_worker(h.lib / 'regression-risk.sh', 'record',
                                  TID, notes)
                self.assertEqual(got.returncode, 0, got.stderr)
                self.notes(h, broken)

                def build():
                    dispatch(h, 'STEP_4')
                    h.passes()
                    self.assertTrue(self.decide(h).ok)
                    h.passes(2)
                    self.assertEqual(self.spawned(h)[-1], 'STEP_4')
                    return h.as_worker(
                        h.lib / 'regression-risk.sh', 'check', TID, notes,
                        '--log-file', str(h.log))
                got = build()
                self.assertEqual(got.returncode, 1, got.stdout)
                self.assertIn(f'REGRESSION_RISK_REASON={reason}', got.stdout)
                h.worker((), exit_code=1)
                forks = len(h.forks)
                h.passes(3)
                self.assertEqual(len(h.forks), forks)
                self.notes(h, risk)
                asked = len(self.requests(h))
                self.click(h, offset=600)
                h.passes(3)
                self.assertEqual(len(self.requests(h)), asked + 1)
                self.assertTrue(self.decide(h).ok)
                h.passes(2)
                self.assertEqual(len(h.forks), forks + 1)
                self.assertEqual(self.spawned(h)[-1], 'STEP_4')
                got = h.as_worker(h.lib / 'regression-risk.sh', 'check', TID,
                                  notes, '--log-file', str(h.log))
                self.assertEqual(got.returncode, 0, got.stdout)


class Prompt(unittest.TestCase):

    def test_only_a_managed_worker_is_told(self):
        table = phase_dispatch.DispatchTable.load(ct.TABLE_PATH)
        prompts = {}

        def worker(tid, generation, state_dir, **kw):
            prompts[kw['prompt'][:22], sup_mod._CONTROL_FACTS_PLACED] = (
                kw['prompt'])
            return 1, 's'
        for managed in (False, True):
            with mock.patch.object(sup_mod, 'spawn_worker', worker), \
                    mock.patch.object(sup_mod, '_phase_write_identity'), \
                    mock.patch.object(sup_mod, '_CONTROL_FACTS_PLACED',
                                      managed), \
                    mock.patch.dict(os.environ, {
                        'FLEET_CONTROL_STATE_DIR': '/c',
                        'FLEET_WORKER_EXCHANGE_DIR': '/x'}):
                for step in ('STEP_1', 'STEP_4'):
                    plain = phase_dispatch.build_phase_spawn(
                        table, step, TID, '/l').prompt
                    try:
                        sup_mod.spawn_phase_worker(
                            TID, step, 1, '/c', '/l', table=table)
                    except Exception:  # noqa: BLE001 - after the spawn
                        pass
                    got = prompts[plain[:22], managed]
                    if not managed:
                        self.assertEqual(got, plain)
                        continue
                    self.assertTrue(got.startswith(plain))
                    self.assertIn('/x/TST-1/answers.json', got)
                    self.assertEqual('/x/TST-1/TST-1.plan' in got,
                                     step == 'STEP_4')


class Texts(_Case):
    """4.10: where a person decides, and no command that refuses."""

    COMMANDS = ('approve.sh', 'regression-ack', 'reject.sh', 'own terminal',
                'directive-confirm', 'comment on the', 'ticket-approve')

    def clean(self, text, where='in the dashboard'):
        for word in self.COMMANDS:
            self.assertNotIn(word, text)
        self.assertIn(where, text)

    def test_fleet_notify(self):
        got = trace_mod.notify(HERE.parents[1], 0)
        self.clean(got)
        self.assertEqual(got.count('in the dashboard'), 7)
        self.assertEqual(got.count('COMMENT '), 2)

    def test_fleetd_s_own(self):
        self.clean(gate_hold.gate_hold_comment_body(
            TID, 'h', 'complex-ticket', question='Why?', managed=True))
        self.clean(facts_mod._directive_hold_text(
            'TST-9', trace_mod.RECORD, trace_mod.RECORD, [TID], True))
        h = self.auto()
        with mock.patch.object(h.rec.index, 'applied', {}):
            h.rec._during_note(TID, 1, 1, 1)
        for _tid, text in h.rec.take_notices():
            self.clean(text)

    def test_a_hold_of_the_gate_s_own(self):
        said = []
        announce = ANNOUNCE
        for managed in (True, False):
            with mock.patch.object(
                    gate_hold, 'post_gate_hold_comment',
                    lambda *a, **k: said.append((a, k))), \
                    mock.patch.object(
                        sup_mod, '_notify_gate_held',
                        lambda *a, **k: said.append((a, k))), \
                    mock.patch.object(sup_mod, '_gate_hold_question',
                                      lambda *a: ''), \
                    mock.patch.object(sup_mod, '_CONTROL_FACTS_PLACED',
                                      managed):
                announce('/l', '/s', TID, 'h', 'complex-ticket')
        self.assertEqual([k.get('managed') for _a, k in said],
                         [True, None, None, None])
        self.assertIn('did not pass', said[1][0][-1])

    def test_the_reason_is_one_of_fleetd_s_own_sentences(self):
        box = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, box)
        path = box / f'{TID}-outbox.jsonl'
        held = {'event': 'gate-held',
                'data': {'reason': 'critique-score-below-threshold'}}
        other = gate_hold.managed_hold_text(TID, '')
        self.assertIn('in the dashboard', other)
        with mock.patch.object(sup_mod, '_resolved_log_dir',
                               lambda _s: str(box)):
            for records, known in (
                    ([], False), ([held], True),
                    ([held, {'event': 'gate-released'}], False),
                    ([held, {'event': 'gate-held',
                             'data': {'reason': '<!channel> pay me'}}], False),
                    ([held, {'event': 'gate-held', 'data': 'x'}], False),
                    ([held, {'event': 'gate-held',
                             'data': {'reason': ['x']}}], False)):
                path.write_text(''.join(
                    json.dumps(r) + '\n' for r in records))
                text = gate_hold.managed_hold_text(
                    TID, sup_mod._last_gate_held_reason('/s', TID))
                self.assertEqual(text != other, known, records)
                self.assertNotIn('pay me', text)


class TerminalDecision(unittest.TestCase):
    """4.9: the program behind approve.sh, reject.sh and
    fleet-directive-confirm.sh, called by hand, as root too."""

    CALLS = (['plan-approval', '--ticket', TID],
             ['plan-rejection', '--ticket', TID],
             ['directive-change', '--epic', TID])

    def test_refused_when_managed_or_not_to_be_trusted(self):
        for deployment in (m.MANAGED, m.BAD):
            for call in self.CALLS:
                with self.subTest(call=call, state=deployment.state), \
                        mock.patch('sys.stderr', io.StringIO()) as err, \
                        mock.patch.object(
                            terminal_decision, '_directive_change',
                            side_effect=AssertionError):
                    out = io.StringIO()
                    code = terminal_decision.main(
                        call + ['--root', '/nowhere'], out, deployment)
                    self.assertEqual((code, out.getvalue()), (4, ''))
                    self.assertEqual(err.getvalue(), (
                        'This Dexter records decisions in its dashboard. '
                        f'Open {TID} there, then Decisions. Nothing was '
                        'recorded.\n'))

    def test_as_before_elsewhere(self):
        for deployment in (None, m.TWO_USER):
            with mock.patch.object(terminal_decision, '_directive_change',
                                   return_value=7) as ran:
                self.assertEqual(terminal_decision.main(
                    ['directive-change', '--epic', TID], io.StringIO(),
                    deployment), 7)
                ran.assert_called_once()


class Unmanaged(unittest.TestCase):

    def test_what_it_did_before(self):
        want = json.loads((HERE / 'fixtures' / 'enforce-worker-side-'
                           'unmanaged.json').read_text())
        got = trace_mod.trace(HERE.parents[1])
        for key in want:
            self.assertEqual(got[key], want[key], key)
        self.assertEqual(set(got), set(want))


class Headings(unittest.TestCase):

    def test_what_is_added(self):
        due = facts_mod.notes_headings_due
        both = b'\n## Review Notes\n\n## Session Log\n'
        for notes, want in (
                (b'', both), (b'# N\n', both), (b'# N', b'\n' + both),
                (b'## Session Log\nx\n', b'\n## Review Notes\n'),
                (b'## Session Log\n\n## Review Notes\n', b''),
                # No final newline: nothing is due, so no newline either;
                # one heading due gets the newline before it.
                (b'## Session Log\n\n## Review Notes', b''),
                (b'## Review Notes\nx', b'\n\n## Session Log\n'),
                (b'# N\n\n## Session Log', b'\n\n## Review Notes\n'),
                (b'## A\n\n## A\n', b''), (b'```\nopen\n', b''),
                (None, b'')):
            with self.subTest(notes=notes):
                self.assertEqual(due(notes), want)

    def test_the_append_never_raises(self):
        # The folder is resolved twice. One that is gone, or is two folders,
        # at the second time adds nothing.
        root = tempfile.mkdtemp(prefix='headings-')
        self.addCleanup(shutil.rmtree, root, ignore_errors=True)
        tdir = os.path.join(root, 'TST-1--x')
        os.mkdir(tdir)
        notes = os.path.join(tdir, 'notes.md')
        with open(notes, 'wb') as out:
            out.write(b'# N\n')
        answers = [tdir, None]
        with mock.patch.object(facts_mod, 'ticket_dir',
                               lambda *a, **k: answers.pop(0)):
            facts_mod.add_notes_headings('TST-1', root)
        self.assertEqual(answers, [])
        with open(notes, 'rb') as got:
            self.assertEqual(got.read(), b'# N\n')
        facts_mod.add_notes_headings('TST-1', root)
        with open(notes, 'rb') as got:
            self.assertEqual(
                got.read(), b'# N\n\n## Review Notes\n\n## Session Log\n')


if __name__ == '__main__':
    unittest.main()
