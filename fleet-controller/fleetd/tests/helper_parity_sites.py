"""Records how each helper call site of the small fleetd modules starts its
process: the argument list, every option, and the child's whole environment.

`record_all()` runs each site once with `subprocess.run` and
`subprocess.Popen` replaced by recorders, in a fixed environment, and returns
`{site: [call, ...]}` with temporary paths replaced by tags. The fixture
`fixtures/helper-parity/sites.json` was written by this module on `main`
before the call sites moved to `fleetd/helper.py`; `test_helper_parity.py`
compares a fresh recording with it.

Write the fixture again (only when a site's start is meant to change):

    python3 fleet-controller/fleetd/tests/helper_parity_sites.py --write

The helper starts of `gate_hold.py` and `pusher.py` are a second set of
sites with a fixture of their own (`sites-gate-hold-pusher.json`, recorded
on `main` before those two modules moved; `test_helper_parity_hold_pusher.py`
compares): add `--gate-hold-pusher`.

The helper starts of `supervisor.py` are a third set (`sites-supervisor.json`,
recorded on `main` before that module moved; `test_helper_parity_supervisor.py`
compares): add `--supervisor`. Worker and sidecar starts are not helpers
(`spawn_backend.py` starts them) and are not in it.

Not a test file. No process is started.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest import mock

_HERE = Path(__file__).resolve().parent
_PLUGIN_ROOT = _HERE.parent.parent
if str(_PLUGIN_ROOT) not in sys.path:
    sys.path.insert(0, str(_PLUGIN_ROOT))

FIXTURE = _HERE / 'fixtures' / 'helper-parity' / 'sites.json'
# The helper starts of `gate_hold.py` and `pusher.py`: a second fixture,
# recorded on `main` before those two modules moved. The first one is not
# written again.
FIXTURE_HOLD_PUSHER = (_HERE / 'fixtures' / 'helper-parity'
                       / 'sites-gate-hold-pusher.json')
# The helper starts of `supervisor.py`: a third fixture, recorded on `main`
# before that module moved.
FIXTURE_SUPERVISOR = (_HERE / 'fixtures' / 'helper-parity'
                      / 'sites-supervisor.json')
_REPO = _PLUGIN_ROOT.parent

_CONSTANTS = {subprocess.PIPE: 'PIPE', subprocess.DEVNULL: 'DEVNULL',
              subprocess.STDOUT: 'STDOUT'}
_STREAMS = ('stdin', 'stdout', 'stderr')
_RETURN_FILE_RE = re.compile(r'fleetd-return-([A-Z]+-[0-9]+)-[^/]*\.txt')
_GATE_SCRATCH_RE = re.compile(r'[^\s"\']*/fleetd-gate-[^/]+/')


class _Recorder:
    def __init__(self, tags, replies=()):
        self.calls = []
        self._tags = tags
        # What each start answers on stdout, in call order ('' after the
        # last): a site that makes a second start only after a usable
        # first answer is then recorded in full.
        self._replies = list(replies)

    def _clean(self, value):
        if isinstance(value, dict):
            return {str(k): self._clean(v) for k, v in sorted(value.items())}
        if isinstance(value, (list, tuple)):
            return [self._clean(v) for v in value]
        if isinstance(value, Path):
            value = str(value)
        if isinstance(value, str):
            for real, tag in self._tags:
                value = value.replace(real, tag)
            value = _GATE_SCRATCH_RE.sub('<GATE-SCRATCH>/', value)
            return _RETURN_FILE_RE.sub(r'fleetd-return-\1-<RANDOM>.txt', value)
        return value

    def _note(self, kind, argv, kwargs):
        options = {}
        for key, val in kwargs.items():
            if key == 'env':
                continue
            if key in _STREAMS and val in _CONSTANTS:
                val = _CONSTANTS[val]
            options[key] = self._clean(val)
        env = kwargs.get('env')
        self.calls.append({
            'call': kind,
            'argv': self._clean(list(argv)),
            'options': dict(sorted(options.items())),
            'env': None if env is None else self._clean(dict(env)),
        })

    def run(self, argv, **kwargs):
        self._note('run', argv, kwargs)
        out = self._replies.pop(0) if self._replies else ''
        return subprocess.CompletedProcess(argv, 0, stdout=out, stderr='')

    def popen(self, argv, **kwargs):
        self._note('Popen', argv, kwargs)
        proc = mock.Mock()
        proc.pid = 4242
        proc.returncode = 0
        proc.communicate.return_value = ('', '')
        return proc


def _lib(tmp, name='lib'):
    """A scratch script folder holding an empty file for every script a
    site looks for."""
    lib = Path(tmp) / name
    lib.mkdir(parents=True, exist_ok=True)
    for script in ('ticket-preamble.sh', 'autonomy.sh', 'worktree.sh',
                   'pipeline-finalize.sh', 'spawn-helper.sh',
                   'gate-check.sh', 'manifest-read.sh', 'ticket-dir.sh',
                   'notes-parse.sh', 'router-step.sh', 'phase-route.sh'):
        (lib / script).write_text('')
    return lib


def _sites(tmp):
    """[(site name, callable)]. Each callable runs one call site."""
    from fleetd import __main__ as main_mod
    from fleetd import lib_sync, orchestration, phase_dispatch, preamble
    from fleetd import router_step

    tmp = Path(tmp)
    lib = _lib(tmp)
    log = tmp / 'logs' / 'TST-1-pipeline.log'
    log.parent.mkdir(parents=True, exist_ok=True)
    log.write_text('2026-01-01T00:00:00Z|META|schema|info|1\n')
    resume = tmp / 'detect-resume.sh'
    resume.write_text('')
    outcome = phase_dispatch.PhaseOutcome('done', 'OK', 'phase-result', 'ok')
    given = {'PATH': '/usr/bin:/bin', 'GIVEN': 'yes'}
    installed = tmp / 'home' / '.claude' / 'plugins' / 'cache' / 'x' / 'fc'
    (installed / 'lib').mkdir(parents=True, exist_ok=True)
    (installed / 'lib' / 'lib-sync-check.sh').write_text('')

    return [
        ('preamble.run_preamble', lambda: preamble.run_preamble(
            'TST-1', project_dir=str(tmp), logs_dir=str(tmp / 'logs'),
            autonomy='auto', branch_flag='b', from_planned=True,
            skip_preflight=True, lib_dir=str(lib), timeout=7)),
        ('orchestration.effective_autonomy', lambda:
            orchestration.effective_autonomy(str(log), lib_dir=str(lib))),
        ('orchestration.effective_autonomy.env', lambda:
            orchestration.effective_autonomy(str(log), lib_dir=str(lib),
                                             timeout=3, env=dict(given))),
        ('orchestration._lib_script', lambda: orchestration._lib_script(
            ['bash', str(lib / 'phase-route.sh'), 'PR-REVIEW', str(log)],
            dict(given))),
        ('orchestration._lib_script.timeout', lambda:
            orchestration._lib_script(['bash', '-c', 'true'], dict(given),
                                      timeout=5)),
        ('orchestration._pr_repo', lambda: orchestration._pr_repo(
            str(log), '12', lib, dict(given))),
        ('orchestration._review_route', lambda: orchestration._review_route(
            str(log), lib, dict(given))),
        ('orchestration._gh', lambda: orchestration._gh(
            ['pr', 'view', '12'], 9, dict(given))),
        ('orchestration.run_worktree', lambda: orchestration.run_worktree(
            {'function': 'release_worktree'},
            {'tid': 'TST-1', 'LOG_FILE': str(log)}, lib_dir=str(lib))),
        ('orchestration.run_finalize', lambda: orchestration.run_finalize(
            {}, {'tid': 'TST-1', 'LOG_FILE': str(log), 'exit_code': 3},
            lib_dir=str(lib))),
        ('phase_dispatch.phase_terminal_write', lambda:
            phase_dispatch.phase_terminal_write(
                'IMPLEMENT', 'implement', outcome, str(log),
                hb_log_file='hb', lib_dir=str(lib))),
        ('phase_dispatch.phase_terminal_write.env', lambda:
            phase_dispatch.phase_terminal_write(
                'IMPLEMENT', 'implement', outcome, str(log),
                lib_dir=str(lib), env=dict(given))),
        ('phase_dispatch.phase_bracket_open', lambda:
            phase_dispatch.phase_bracket_open(
                'IMPLEMENT', 'implement', 'TST-1', str(log),
                description='d', model='m', lib_dir=str(lib))),
        ('phase_dispatch.phase_bracket_open.env', lambda:
            phase_dispatch.phase_bracket_open(
                'IMPLEMENT', 'implement', 'TST-1', str(log),
                lib_dir=str(lib), env=dict(given))),
        ('phase_dispatch.capture_phase_return', lambda:
            phase_dispatch.capture_phase_return(
                'TST-1', 'IMPLEMENT', 'text', lib_dir=str(lib))),
        ('phase_dispatch.capture_phase_return.attempt', lambda:
            phase_dispatch.capture_phase_return(
                'TST-1', 'IMPLEMENT', 'text', attempt=2, lib_dir=str(lib))),
        ('phase_dispatch.adopt_position_via_detect_resume', lambda:
            phase_dispatch.adopt_position_via_detect_resume(
                'TST-1', project_dir=str(tmp), script=str(resume))),
        ('phase_dispatch.adopt_position_via_detect_resume.no_cwd', lambda:
            phase_dispatch.adopt_position_via_detect_resume(
                'TST-1', script=str(resume))),
        ('phase_dispatch.resolve_ticket_type', lambda:
            phase_dispatch.resolve_ticket_type('TST-1', lib_dir=str(lib))),
        ('phase_dispatch.resolve_ticket_type.default_lib', lambda:
            phase_dispatch.resolve_ticket_type('TST-1')),
        ('phase_dispatch.resolve_ticket_complexity', lambda:
            phase_dispatch.resolve_ticket_complexity(
                'TST-1', repos_root=str(tmp), lib_dir=str(lib))),
        ('phase_dispatch.resolve_ticket_complexity.default_lib', lambda:
            phase_dispatch.resolve_ticket_complexity('TST-1')),
        ('phase_dispatch.run_gate_check', lambda:
            phase_dispatch.run_gate_check('TST-1', str(log), 'hb',
                                          mode='reapprove',
                                          lib_dir=str(lib))),
        ('__main__._run_startup_env_check', lambda:
            main_mod._run_startup_env_check(str(tmp / 'state'))),
        ('router_step.run_group', lambda: router_step.run_group(
            ['bash', str(lib / 'router-step.sh'), 'inspector'], 11,
            cwd=str(tmp), env=dict(given))),
        ('router_step.run_group.bare', lambda: router_step.run_group(
            ['bash', str(lib / 'router-step.sh'), 'inspector'], 11)),
        ('router_step._run', lambda: router_step._run(
            ['bash', str(lib / 'router-step.sh'), 'post-spawn'], 13,
            cwd=str(tmp), lib_dir=str(lib))),
        ('lib_sync.check', lambda: lib_sync.check(
            root=str(installed), home=str(tmp / 'home'))),
    ]


def _sites_hold_pusher(tmp):
    """[(site name, callable, replies)] for every helper start of
    `gate_hold.py` and `pusher.py`. `.default_lib` variants hand no folder
    in, so the site looks the lib folder up itself."""
    from fleetd import gate_hold, pusher

    tmp = Path(tmp)
    skills = tmp / 'plugin'
    lib = skills / 'lib'
    lib.mkdir(parents=True, exist_ok=True)
    for script in ('gate-check.sh', 'manifest-read.sh', 'linear-api.sh',
                   'events.sh', 'hold-question.sh', 'board-cursor.sh'):
        (lib / script).write_text('')
    (lib / 'board-drivers').mkdir(exist_ok=True)
    driver = lib / 'board-drivers' / 'linear.sh'
    driver.write_text('')
    flow = skills / 'skills' / 'ticket-flow' / 'flow.sh'
    flow.parent.mkdir(parents=True, exist_ok=True)
    flow.write_text('')
    fleet_lib = tmp / 'fleet-lib'
    fleet_lib.mkdir(exist_ok=True)
    (fleet_lib / 'fleet-notify.sh').write_text('')
    log = tmp / 'logs' / 'TST-1-pipeline.log'
    log.parent.mkdir(parents=True, exist_ok=True)
    log.write_text('2026-01-01T00:00:00Z|META|schema|info|1\n')
    given = {'PATH': '/usr/bin:/bin', 'GIVEN': 'yes'}
    held_at = '2026-01-01T00:00:00Z'
    me = '{"id": "bot"}'

    return [
        ('gate_hold.run_entry_gate', lambda: gate_hold.run_entry_gate(
            'TST-1', 'hb', lib_dir=str(lib), timeout=7,
            log_file=str(log)), ()),
        ('gate_hold.run_reapprove_gate', lambda:
            gate_hold.run_reapprove_gate('TST-1', lib_dir=str(lib)), ()),
        ('gate_hold.run_entry_gate.default_lib', lambda:
            gate_hold.run_entry_gate('TST-1', 'hb'), ()),
        ('gate_hold._read_ticket_manifest', lambda:
            gate_hold._read_ticket_manifest(
                'TST-1', lib_dir=str(lib), repos_root=str(tmp)), ()),
        ('gate_hold._read_ticket_manifest.no_root', lambda:
            gate_hold._read_ticket_manifest('TST-1', lib_dir=str(lib),
                                            timeout=4), ()),
        ('gate_hold._read_ticket_manifest.default_lib', lambda:
            gate_hold._read_ticket_manifest('TST-1'), ()),
        ('gate_hold.probe_human_answer', lambda:
            gate_hold.probe_human_answer(
                'TST-1', 'hold-1', held_at, lib_dir=str(lib)), (me, '[]')),
        ('gate_hold.probe_human_answer.timeout', lambda:
            gate_hold.probe_human_answer(
                'TST-1', 'hold-1', held_at, lib_dir=str(lib), timeout=9),
            (me, '[]')),
        ('gate_hold._emit_human_hold_released', lambda:
            gate_hold._emit_human_hold_released('TST-1', lib_dir=str(lib)),
            ()),
        ('gate_hold.post_human_hold_comment', lambda:
            gate_hold.post_human_hold_comment(
                'TST-1', 'hold-1', 'the plan', [('1', 'Which one?')],
                lib_dir=str(lib)), ()),
        ('gate_hold.hold_question', lambda: gate_hold.hold_question(
            'TST-1', 'complex-ticket', str(log), lib_dir=str(lib)), ()),
        ('gate_hold.hold_question.no_reason', lambda:
            gate_hold.hold_question('TST-1', None, str(log),
                                    lib_dir=str(lib), timeout=3), ()),
        ('gate_hold.post_gate_hold_comment', lambda:
            gate_hold.post_gate_hold_comment(
                'TST-1', 'hold-1', 'complex-ticket', lib_dir=str(lib)), ()),
        ('gate_hold.post_gate_hold_comment.question', lambda:
            gate_hold.post_gate_hold_comment(
                'TST-1', 'hold-1', 'complex-ticket', lib_dir=str(lib),
                timeout=8, question='Approve the plan.'), ()),
        ('gate_hold.clear_needs_info_on_release', lambda:
            gate_hold.clear_needs_info_on_release(
                'TST-1', lib_dir=str(lib)), ()),
        ('gate_hold.clear_needs_info_on_release.env', lambda:
            gate_hold.clear_needs_info_on_release(
                'TST-1', lib_dir=str(lib), timeout=6, env=dict(given)), ()),
        ('pusher._notify_stalled', lambda: pusher._notify_stalled(
            str(fleet_lib), str(tmp / 'state'), 'TST-1', 'linear', 3, 5),
            ()),
        # No ticket: the notice still goes out, with an empty ticket.
        ('pusher._notify_stalled.no_ticket', lambda: pusher._notify_stalled(
            str(fleet_lib), str(tmp / 'state'), None, 'linear', 3, 5), ()),
        ('pusher._cursor_get', lambda: pusher._cursor_get(
            dict(given), str(lib), 'TST-1', 'linear'), ('4',)),
        ('pusher._cursor_get.no_env', lambda: pusher._cursor_get(
            None, str(lib), 'TST-1', 'linear'), ('4',)),
        ('pusher._cursor_get.default_lib', lambda: pusher._cursor_get(
            dict(given), None, 'TST-1', 'linear'), ('4',)),
        ('pusher._cursor_adopt', lambda: pusher._cursor_adopt(
            dict(given), str(lib), 'TST-1', 'linear'), ()),
        ('pusher._cursor_advance', lambda: pusher._cursor_advance(
            dict(given), str(lib), 'TST-1', 'linear', 4), ()),
        ('pusher._cursor_note_failure', lambda: pusher._cursor_note_failure(
            dict(given), str(lib), 'TST-1', 'linear'), ()),
        ('pusher._cursor_get_attempts', lambda: pusher._cursor_get_attempts(
            dict(given), str(lib), 'TST-1', 'linear'), ('2',)),
        ('pusher._driver_apply', lambda: pusher._driver_apply(
            dict(given), str(driver), 'TST-1', 'gate-held', 3,
            {'reason': 'complex-ticket'}), ()),
        ('pusher._driver_apply.no_data', lambda: pusher._driver_apply(
            None, str(driver), 'TST-1', 'gate-held', 3, None), ()),
    ]


def _sites_supervisor(tmp):
    """[(site name, callable, replies)] for every helper start of
    `supervisor.py`. A module function is called as it is. A method is
    called on a `Supervisor` built for the call (never started: no lock, no
    loop, spawning off). `.default_lib` variants hand no folder in, so the
    site looks the pipeline's lib folder up itself; the others replace that
    one lookup with a scratch folder, so the start is recorded in every
    environment."""
    from fleetd import phase_dispatch
    from fleetd import supervisor as sup_mod

    tmp = Path(tmp)
    fleet_lib = tmp / 'fleet-lib'
    fleet_lib.mkdir(exist_ok=True)
    for script in ('fleet-feedback.sh', 'fleet-detect.sh', 'fleet-notify.sh',
                   'fleet-reconcile.sh', 'fleet-dispatch.sh'):
        (fleet_lib / script).write_text('')
    lib = tmp / 'plugin' / 'lib'
    lib.mkdir(parents=True, exist_ok=True)
    for script in ('events.sh', 'merge-poll.sh'):
        (lib / script).write_text('')
    state = tmp / 'state'
    state.mkdir(exist_ok=True)
    ws = tmp / 'work space'
    ws.mkdir(exist_ok=True)
    given = {'PATH': '/usr/bin:/bin', 'GIVEN': 'yes'}
    # A value with a space, both quotes, `$(`, a backtick, `;`, a glob and
    # a non-ASCII letter: how each site hands it on is part of its start.
    odd = 'a b\'c"d$(e)`f`;g*h é'
    scans = '{"pipelines": []}'

    def sup():
        return sup_mod.Supervisor(
            state_dir=str(state), pidfile=str(tmp / 'fleetd.pid'),
            fleet_lib_dir=str(fleet_lib), spawn_enabled=False)

    def with_lib(call):
        """`call` with the pipeline lib lookup answering the scratch lib."""
        def run():
            with mock.patch.object(phase_dispatch, 'ticket_auto_lib_dir',
                                   return_value=lib):
                return call()
        return run

    def instance(call):
        """`call(supervisor)` with the instance id the module read at its
        import replaced by the default, so the queue file name is fixed."""
        def run():
            with mock.patch.object(sup_mod, 'FLEET_INSTANCE_ID', 'default'):
                return call(sup())
        return run

    def adopted(s):
        s._children.add(tid='TST-12', pid=1, adopted=True)
        s._children.add(tid='TST-13', pid=2, adopted=True)
        s._children.add(tid='TST-14', pid=3, adopted=False)
        return s.reconcile_orphaned_tickets()

    return [
        ('supervisor._read_confidence_predicted', lambda:
            sup_mod._read_confidence_predicted('TST-1', str(fleet_lib)),
            ('0.9',)),
        # No ticket id: the environment holds the name with no value.
        ('supervisor._read_confidence_predicted.no_ticket', lambda:
            sup_mod._read_confidence_predicted(None, fleet_lib), ()),
        ('supervisor.DetectionCycle.run', lambda:
            sup_mod.DetectionCycle(fleet_lib_dir=str(fleet_lib),
                                   cycle_timeout=7).run(ws), (scans,)),
        ('supervisor.DetectionCycle.run.cache', lambda:
            sup_mod.DetectionCycle(fleet_lib_dir=str(fleet_lib)).run(
                str(state), cache=sup_mod.CycleCache()), (scans,)),
        # No folder handed in: fleet-controller's own lib folder.
        ('supervisor.DetectionCycle.run.default_lib', lambda:
            sup_mod.DetectionCycle().run(str(state)), (scans,)),
        ('supervisor._notify_worker_event', lambda:
            sup_mod._notify_worker_event(
                str(fleet_lib), str(state), 'TST-1', 'crashed', 'exit 3'),
            ()),
        ('supervisor._notify_worker_event.no_detail', lambda:
            sup_mod._notify_worker_event(
                fleet_lib, state, 'TST-1', 'dead-lettered'), ()),
        ('supervisor._notify_worker_event.none', lambda:
            sup_mod._notify_worker_event(
                str(fleet_lib), str(state), None, None, None), ()),
        ('supervisor._notify_worker_event.odd', lambda:
            sup_mod._notify_worker_event(
                str(fleet_lib), str(ws), odd, '-x', odd + '\n2'), ()),
        ('supervisor._notify_gate_stop', lambda:
            sup_mod._notify_gate_stop(
                str(fleet_lib), str(state), 'TST-1', 'EXEC_NO_ARTIFACT',
                'no plan'), ()),
        ('supervisor._notify_gate_stop.env', lambda:
            sup_mod._notify_gate_stop(
                str(fleet_lib), str(state), 'TST-1', 'EXEC_NO_ARTIFACT',
                env=dict(given)), ()),
        ('supervisor._notify_gate_stop.none', lambda:
            sup_mod._notify_gate_stop(
                str(fleet_lib), str(state), None, 'EXEC_NO_ARTIFACT', None),
            ()),
        ('supervisor._notify_gate_stop.odd', lambda:
            sup_mod._notify_gate_stop(
                str(fleet_lib), str(ws), odd, odd, odd), ()),
        # No code: nothing is started.
        ('supervisor._notify_gate_stop.no_code', lambda:
            sup_mod._notify_gate_stop(
                str(fleet_lib), str(state), 'TST-1', ''), ()),
        ('supervisor._emit_verify_failed_retrying', with_lib(lambda:
            sup_mod._emit_verify_failed_retrying('TST-1', 2, 3)), ()),
        ('supervisor._emit_verify_failed_retrying.none', with_lib(lambda:
            sup_mod._emit_verify_failed_retrying(None, None, None)), ()),
        ('supervisor._emit_verify_failed_retrying.odd', with_lib(lambda:
            sup_mod._emit_verify_failed_retrying(odd, odd, 3)), ()),
        ('supervisor._emit_verify_failed_retrying.default_lib', lambda:
            sup_mod._emit_verify_failed_retrying('TST-1', 1, 3), ()),
        ('supervisor._notify_hold', lambda: sup_mod._notify_hold(
            str(fleet_lib), str(state), 'TST-1', 'created'), ()),
        ('supervisor._notify_hold.none', lambda: sup_mod._notify_hold(
            fleet_lib, state, None, None), ()),
        ('supervisor._notify_hold.odd', lambda: sup_mod._notify_hold(
            str(fleet_lib), str(ws), odd, odd), ()),
        ('supervisor._notify_gate_held', lambda: sup_mod._notify_gate_held(
            str(fleet_lib), str(state), 'TST-1', 'hold-1',
            'complex ticket'), ()),
        ('supervisor._notify_gate_held.question', lambda:
            sup_mod._notify_gate_held(
                str(fleet_lib), str(state), 'TST-1', None, 'complex ticket',
                question='Approve the plan.'), ()),
        ('supervisor._notify_gate_held.odd', lambda:
            sup_mod._notify_gate_held(
                str(fleet_lib), str(ws), 'TST-1', odd, odd, question=odd),
            ()),
        ('supervisor.Supervisor.reconcile_orphaned_tickets', instance(
            lambda s: s.reconcile_orphaned_tickets()), ()),
        ('supervisor.Supervisor.reconcile_orphaned_tickets.scope', instance(
            lambda s: s.reconcile_orphaned_tickets(
                scope_tids={'TST-2', 'TST-1'})), ()),
        ('supervisor.Supervisor.reconcile_orphaned_tickets.adopted',
         instance(adopted), ()),
        ('supervisor.Supervisor._notify_version_drift', instance(
            lambda s: s._notify_version_drift('fleetd 1.0.0 runs, 1.1.0 is '
                                              'installed')), ()),
        ('supervisor.Supervisor._notify_version_drift.odd', instance(
            lambda s: s._notify_version_drift(odd)), ()),
        ('supervisor.Supervisor._bash_dispatch', instance(
            lambda s: s._bash_dispatch('true')), ()),
        ('supervisor.Supervisor._bash_dispatch.extra', instance(
            lambda s: s._bash_dispatch(
                'true', timeout=5, extra_env={'EXTRA': 'yes', 'PATH': '/x'})),
         ()),
        ('supervisor.Supervisor.dispatch_epic', instance(
            lambda s: s.dispatch_epic('TST-100')), ()),
        ('supervisor.Supervisor.dispatch_epic.dry_run', instance(
            lambda s: s.dispatch_epic('TST-100', dry_run=True)), ()),
        ('supervisor.Supervisor.dispatch_epic.resume', instance(
            lambda s: s.dispatch_epic('TST-100', resume=True)), ()),
        ('supervisor.Supervisor.dispatch_epic.dry_run_resume', instance(
            lambda s: s.dispatch_epic(odd, dry_run=True, resume=True)), ()),
        # Not a text: the environment holds its text form.
        ('supervisor.Supervisor.dispatch_epic.none', instance(
            lambda s: s.dispatch_epic(None)), ()),
        ('supervisor.Supervisor.stop_epic', instance(
            lambda s: s.stop_epic('TST-100', 'operator asked')), ()),
        ('supervisor.Supervisor.stop_epic.no_reason', instance(
            lambda s: s.stop_epic('TST-100')), ()),
        ('supervisor.Supervisor.stop_epic.odd', instance(
            lambda s: s.stop_epic(odd, odd)), ()),
        ('supervisor.Supervisor._merge_poll_sweep', with_lib(instance(
            lambda s: s._merge_poll_sweep())), ()),
        ('supervisor.Supervisor._merge_poll_sweep.default_lib', instance(
            lambda s: s._merge_poll_sweep()), ()),
        ('supervisor.Supervisor._score_export_sweep', instance(
            lambda s: s._score_export_sweep()), ()),
    ]


BASE_ENV = {'PATH': '/usr/bin:/bin', 'LANG': 'C', 'MARKER': 'from-fleetd'}


def record_all(extra_env=None, strict=True, sites=None):
    """{site: [call, ...]} for every site, in the fixed environment
    `BASE_ENV` plus `extra_env`, with `HOME` a scratch folder. `strict`
    False leaves `FLEETD_HELPER_STRICT` out, as fleetd itself runs.
    `sites` is `_sites` (the default), `_sites_hold_pusher` or
    `_sites_supervisor`."""
    out = {}
    with tempfile.TemporaryDirectory(prefix='helper-parity-') as tmp:
        real_tmp = str(Path(tmp).resolve())
        home = Path(real_tmp) / 'home'
        home.mkdir()
        env = dict(BASE_ENV, HOME=str(home), **(extra_env or {}))
        if strict:
            env['FLEETD_HELPER_STRICT'] = '1'
        env = dict(sorted(env.items()))
        tags = [(real_tmp, '<TMP>'), (tmp, '<TMP>'), (str(_REPO), '<REPO>')]
        with mock.patch.dict(os.environ, env, clear=True):
            for entry in (sites or _sites)(real_tmp):
                name, call = entry[0], entry[1]
                rec = _Recorder(tags, entry[2] if len(entry) > 2 else ())
                with mock.patch('subprocess.run', rec.run), \
                        mock.patch('subprocess.Popen', rec.popen):
                    try:
                        call()
                    except SystemExit:
                        pass
                    except Exception as exc:  # noqa: BLE001 - the start is
                        # what is recorded; what the site makes of an empty
                        # answer is not.
                        rec.calls.append({'raised': type(exc).__name__})
                out[name] = rec.calls
    return out


def record_scenarios(sites=None):
    """The environments a fixture holds: no `CLAUDE_SKILLS_LIB`; one
    inherited from fleetd's own environment; one set to the empty string;
    and the first again without the tests' strict switch."""
    return {
        'plain': record_all(sites=sites),
        'skills-lib-inherited': record_all(
            {'CLAUDE_SKILLS_LIB': '/inherited/skills/lib'}, sites=sites),
        'skills-lib-empty': record_all({'CLAUDE_SKILLS_LIB': ''},
                                       sites=sites),
        'no-strict': record_all(strict=False, sites=sites),
    }


def main(argv):
    if '--supervisor' in argv:
        chosen, fixture = _sites_supervisor, FIXTURE_SUPERVISOR
    elif '--gate-hold-pusher' in argv:
        chosen, fixture = _sites_hold_pusher, FIXTURE_HOLD_PUSHER
    else:
        chosen, fixture = None, FIXTURE
    data = record_scenarios(chosen)
    text = json.dumps(data, indent=1, sort_keys=True) + '\n'
    if '--write' in argv:
        fixture.parent.mkdir(parents=True, exist_ok=True)
        fixture.write_text(text)
        print(f'wrote {fixture}')
        return 0
    sys.stdout.write(text)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
