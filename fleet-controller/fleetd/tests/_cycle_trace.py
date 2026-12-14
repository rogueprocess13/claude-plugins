"""Frozen phase-dispatch cycle trace, flag off (control-recorded-facts,
slice 0, design "Frozen fixtures").

Drives a real `Supervisor` through whole phase-dispatch cycles and records
what fleetd did: every transition-hook call, every spawn (step, phase,
agent, generation, reason, from-step), every gate-check call, every
terminal and hold, the lines fleetd wrote to the pipeline log, the lines it
printed, the stored position and hold after each step, and the file names
under the state directory. Times, pids, run ids, session ids and the scratch
path are replaced by `@TS@`, `@PID@`, `@UUID@` and `@DIR@`.

Settings fleetd reads once at import (for example `FLEET_WORKER_AUTONOMY`,
`FLEET_MAX_CONCURRENT`) come from the environment the test runs in; CI and
`make test` leave them unset, as the recording did.

Recorded with `FLEET_CONTROL_FACTS` and `FLEET_CONTROL_FACTS_DIR` unset, on
`main`, before any caller of the control-recorded-facts change exists. The
test `test_control_facts_off_cycle_trace.py` runs the same scenarios and
compares; a difference that is not in design "Default-path changes" stops
the slice that caused it.

Hermetic: no worker is forked (a fake spawn backend hands out pids), no
model runs, no network or tracker call is made. The worker's own output is
written by the scenario, as an honest worker would write it. The pipeline's
deterministic scripts that need a full ticket (gate check, outcome label,
completeness, flow triggers, plan commit) are stubs that log their call and
answer from the scenario; `plan-review.sh` and `detect-resume.sh` are the
checkout's real scripts.

Re-record (from the repository root, only when a reviewed change means to
alter fleetd's flag-off behaviour):

    python3 fleet-controller/fleetd/tests/_cycle_trace.py --write
"""

import argparse
import io
import json
import os
import re
import stat
import sys
import tempfile
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

# fleetd reads many settings into module constants when it is imported
# (FLEETD_SPAWN_ENABLED, FLEET_MAX_CONCURRENT, CLAUDE_CMD, FLEET_STORE_ENABLE,
# ...). Import it with every setting of the host's own fleet, pipeline and
# Claude Code session removed, so the trace is the same on any machine and in
# CI, then give the host's environment back. Settings the trace depends on
# are passed or patched explicitly below (spawn on, phase dispatch on).
_SCRUB_PREFIXES = ('FLEET', 'CLAUDE', 'TICKET_', 'LINEAR_', 'SLACK_', 'OTEL_',
                   'MERGE_POLL_', 'GITHUB_', 'GH_')
_SCRUB_NAMES = ('REPOS_ROOT', 'LOG_FILE', 'TAP_LOG', 'HB_LOG_FILE', 'AUTONOMY',
                'MERGE_POLICY', 'UAT_POLICY', 'COMPLEXITY', 'TICKET_ID')
_host_env = dict(os.environ)
for _name in list(os.environ):
    if _name.startswith(_SCRUB_PREFIXES) or _name in _SCRUB_NAMES:
        del os.environ[_name]
os.environ['FLEET_STARTUP_ENV_CHECK'] = 'false'

from fleetd import gate_hold  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import preamble as preamble_mod  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402

os.environ.clear()
os.environ.update(_host_env)

REPO_ROOT = Path(__file__).resolve().parents[3]
CHECKOUT_LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
TABLE_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
              / 'dispatch-table.json')
DETECT_RESUME = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills'
                 / 'ticket-detect-resume' / 'detect-resume.sh')
FIXTURE = (Path(__file__).resolve().parent / 'fixtures'
           / 'control-facts-off' / 'cycle-trace.json')

TID = 'TST-1'
TS = '2026-12-11T00:00:00Z'

# Names this change adds, and settings that would change the layout or the
# paths a cycle takes. All unset while recording and comparing.
UNSET = ('FLEET_CONTROL_FACTS', 'FLEET_CONTROL_FACTS_DIR',
         'FLEET_CONTROL_STATE_DIR', 'FLEET_WORKER_EXCHANGE_DIR',
         'FLEET_SCRIPT_ROOT', 'FLEET_OBSERVER_ENABLE',
         'FLEET_TRACE_PROPAGATE_ENABLE', 'TICKET_ROUTER_PLAN_REVIEW',
         'FLEET_WORKER_ENV_MODE', 'FLEET_INSTANCE_ID', 'FLEET_GENERATION',
         'FLEET_WORKER_PID', 'FLEET_DETECT_RESUME_SCRIPT',
         # The `META|model` value of the PR-REVIEW bracket fleetd opens
         # (#1012): the host's model would otherwise be frozen.
         'ANTHROPIC_MODEL')

# Scripts replaced by a stub that logs its call. `gate-check.sh` answers
# with the next exit code the scenario queued.
_STUBBED = ('outcome-label-check.sh', 'planned-feedback-write.sh',
            'return-completeness-check.sh', 'flow-run.sh', 'plan-commit.sh',
            'router-step.sh', 'prescan-run.sh')

_STUB = '''#!/usr/bin/env bash
printf '%s %s\\n' "$(basename "$0")" "${1:-}" >> "@RAN@"
echo "PLANNED_FEEDBACK=skip"
echo "FLOW_RC=0"
exit 0
'''

_FLOW_STUB = '''#!/usr/bin/env bash
printf 'flow.sh %s %s\\n' "${1:-}" "${2:-}" >> "@RAN@"
echo "FLOW_RC=0"
exit 0
'''

# The gate's exit code comes from the scenario. Like the real
# gate-check.sh (called `gate-check.sh <TID> <LOG> <HB_LOG> --mode <mode>`)
# the stub writes its own lines to the log it was given, in the real
# script's shapes, so a hold is visible in the log: entry `GATE|gate|start|`
# then `GATE|gate|done|auto-approved` (0), `GATE|gate|fail|held: complex
# ticket` (1) or `META|gate-stop|fail|...` (2); reapprove
# `GATE|reapprove|done|` (0), `GATE|reapprove|fail|held: ...` (1) or a
# gate-stop (2).
_GATE_STUB = '''#!/usr/bin/env bash
log="${2:-}"
mode=""
while [ $# -gt 0 ]; do
  if [ "$1" = "--mode" ]; then mode="$2"; fi
  shift
done
rc=$(head -n1 "@RC@" 2>/dev/null)
rc=${rc:-0}
tail -n +2 "@RC@" > "@RC@.next" 2>/dev/null && mv "@RC@.next" "@RC@"
printf 'gate-check.sh %s rc=%s\\n' "$mode" "$rc" >> "@RAN@"
_line() { [ -n "$log" ] && printf '%s|%s\\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >> "$log"; }
case "$mode:$rc" in
reapprove:0) _line "GATE|reapprove|done|" ;;
reapprove:1) _line "GATE|reapprove|fail|held: the amended plan needs a person's approval; a policy approval (ticket-pr-iterate's) does not count." ;;
*:0) _line "GATE|gate|start|"; _line "GATE|gate|done|auto-approved" ;;
*:1) _line "GATE|gate|start|"; _line "GATE|gate|fail|held: complex ticket" ;;
*) _line "META|gate-stop|fail|EXEC_NO_ARTIFACT — stub gate-stop" ;;
esac
exit "$rc"
'''


def _norm(text, root):
    text = str(text).replace(str(root), '@DIR@')
    text = re.sub(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?'
                  r'(Z|[+-]\d{2}:\d{2})?', '@TS@', text)
    text = re.sub(r'pid \d+', 'pid @PID@', text)
    text = re.sub(r'@TS@-\d+', '@TS@-@PID@', text)
    text = re.sub(r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-'
                  r'[0-9a-f]{12}', '@UUID@', text)
    text = re.sub(r'fleetd\[\d+\]', 'fleetd[@PID@]', text)
    return text


class _Backend(spawn_backend.SpawnBackend):
    """Starts nothing. Hands out fixed pids and records the agent asked
    for."""

    def __init__(self, harness):
        self.h = harness
        self.next_pid = 990001

    def start(self, spec):
        pid = self.next_pid
        self.next_pid += 1
        argv = list(spec.argv)
        agent = argv[argv.index('--agent') + 1] if '--agent' in argv else ''
        self.h.agents[pid] = agent
        return spawn_backend.Handle(pid, None, spec.kind, True)

    def signal(self, handle, sig):
        return True

    def alive(self, handle):
        return False

    def collect(self):
        return []

    def reap(self, handle):
        return True


class Harness:
    """One scenario: a scratch tickets root, a supervisor, and the record."""

    def __init__(self, complexity):
        self.complexity = complexity
        self.agents = {}
        self.events = []

    def __enter__(self):
        self._stack = ExitStack()
        self._tmp = tempfile.TemporaryDirectory(prefix='fleetd-cycle-trace-')
        self.root = Path(self._tmp.name).resolve()
        self._stack.callback(self._tmp.cleanup)
        self._workspace()
        self._lib()
        self._env()
        self._patches()
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'),
            spawn_enabled=True, max_concurrent=3, claude_bin='claude')
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)
        return self

    def __exit__(self, *exc):
        self._stack.close()
        return False

    # ── set-up ─────────────────────────────────────────────────────────────

    def _workspace(self):
        root = self.root
        self.ticket_dir = root / f'{TID}--thing'
        for sub in ('logs', 'home', 'repos/app', 'scratch', 'lib'):
            (root / sub).mkdir(parents=True)
        (root / 'scratch').chmod(stat.S_IRWXU)
        self.ticket_dir.mkdir()
        self.state_dir = root / 'logs'
        self.log = self.state_dir / f'{TID}-pipeline.log'
        self.log.write_text(f'{TS}|META|schema|info|1\n')
        (self.ticket_dir / 'context.md').write_text(f'# {TID}\n\nDo it.\n')
        (self.ticket_dir / 'notes.md').write_text(
            '# Notes\n\n## Complexity\n\n'
            f'**Score:** {self.complexity}\n**Weighted:** 3\n'
            '**Axes:** multi-service\n**Reason:** two services\n')
        if self.complexity == 'complex':
            change = root / 'openspec' / 'changes' / 'tst-1-thing'
            (change / 'specs').mkdir(parents=True)
            (change / 'tasks.md').write_text('- [ ] 1.1 do it\n')
            (change / 'design.md').write_text('# Design\n')
        else:
            (self.ticket_dir / 'simple-fix.md').write_text('# Simple fix\n')
        self.env_file = root / 'scratch' / f'ticket-auto-{TID}-env.sh'
        self.env_file.write_text(f'REPOS_ROOT={root}\nTICKET_ID={TID}\n')
        self.ran = root / 'ran.txt'
        self.ran.write_text('')
        self.rc = root / 'gate-rc.txt'
        self.rc.write_text('')

    def _lib(self):
        """The checkout's lib, entry by entry, with the stubs in place."""
        lib = self.root / 'lib'
        for entry in CHECKOUT_LIB.iterdir():
            (lib / entry.name).symlink_to(entry)
        for name, text in ([(n, _STUB) for n in _STUBBED]
                           + [('gate-check.sh', _GATE_STUB),
                              ('flow.sh', _FLOW_STUB)]):
            path = lib / name
            if path.is_symlink() or path.exists():
                path.unlink()
            path.write_text(text.replace('@RAN@', str(self.ran))
                            .replace('@RC@', str(self.rc)))
            path.chmod(0o755)
        self.lib = lib

    def _env(self):
        root = self.root
        env = {
            'HOME': str(root / 'home'),
            'REPOS_ROOT': str(root),
            'FLEET_PIPELINE_LOG_DIR': str(self.state_dir),
            'TICKET_TMP_DIR': str(root / 'scratch'),
            'CLAUDE_SKILLS_LIB': str(self.lib),
            'FLEET_TICKET_FLOW_SH': str(self.lib / 'flow.sh'),
            'FLEET_DISPATCH_TABLE': str(TABLE_PATH),
            'TICKET_FLOW_LOCK_DIR': str(root / 'scratch'),
            router_step.FLAG: 'true',
            'CLAUDE_BIN': 'claude',
        }
        patch = mock.patch.dict(os.environ, env)
        self._stack.enter_context(patch)
        for key in UNSET:
            os.environ.pop(key, None)

    def _patches(self):
        stack = self._stack
        h = self

        stack.enter_context(mock.patch.object(
            sup_mod, 'FLEET_PHASE_DISPATCH_ENABLE', True))
        previous = spawn_backend.set_for_test(_Backend(self))
        stack.callback(spawn_backend.set_for_test, previous)

        def _preamble(tid, autonomy='', from_planned=False, **_kw):
            fields = {'LOG_FILE': str(h.log), 'HB_LOG_FILE': '',
                      'ENV_FILE': str(h.env_file),
                      'REPOS_ROOT': str(h.root), 'BASE_BRANCH': 'develop'}
            return preamble_mod.PreambleResult(
                True, preamble_mod.ACTION_PROCEED, 0, '', fields, '')

        real_hook = phase_mod.transition_hook

        def _hook(tid, step_from, step_to, position):
            verdict = real_hook(tid, step_from, step_to, position)
            h.events.append({'hook': step_to, 'from': step_from,
                             'position': position, 'verdict': verdict})
            return verdict

        real_spawn_phase_worker = sup_mod.spawn_phase_worker

        def _spawn_phase_worker(tid, step_id, generation, state_dir,
                                log_file, **kw):
            pid, session_id, spawn = real_spawn_phase_worker(
                tid, step_id, generation, state_dir, log_file, **kw)
            h.events.append({
                'spawn': step_id, 'phase': spawn.phase,
                'agent': h.agents.get(pid, ''), 'generation': generation,
                'reason': kw.get('reason', ''),
                'from_step': kw.get('from_step', '') or '',
                'sequence_index': kw.get('sequence_index'),
                'bracket_open': bool(kw.get('bracket_open'))})
            return pid, session_id, spawn

        def _finalize(table, tid, exit_code, gate_stop_code, log_file,
                      **kw):
            h.events.append({'terminal': exit_code,
                             'gate_stop_code': gate_stop_code or '',
                             'already_logged': bool(
                                 kw.get('already_logged'))})
            return []

        def _post_spawn(phase, tid, log_file, text, **kw):
            verdict = h.verdict
            if phase in ('VERIFY', 'PR-REVIEW'):
                # The real post-spawn's route anchor, before its record
                # (#1012 review M1). Written with TS: not in the trace.
                with open(log_file, 'a') as fh:
                    fh.write(f'{TS}|META|phase-route-anchor|info|'
                             f'{phase} attempt=1\n')
            if verdict:
                payload = {'schema_version': 1, 'phase': phase,
                           'verifier': 'x', 'claimed_verdict': verdict,
                           'parse_status': 'ok', 'parse_error': ''}
                with open(log_file, 'a') as fh:
                    fh.write(f'{TS}|META|phase-result|info|'
                             f'{json.dumps(payload)}\n')
            return router_step.PostSpawn(True, '', '')

        def _record(kind):
            def _fn(*a, **kw):
                h.events.append({kind: [str(x) for x in a[2:4]]})
            return _fn

        def _merge(*a, **kw):
            h.events.append({'auto_merge': 'skipped'})
            return orchestration.StepResult(
                'auto_merge', orchestration.SKIPPED, 'probe', False, None)

        def _feedback(*a, **kw):
            h.events.append({'pr_feedback_check': h.feedback})
            return orchestration.StepResult(
                'pr_feedback_check', orchestration.OK, h.feedback, False, 0)

        no_retro = router_step.RetroCheck(False, (), False, True, '')
        skip = router_step.Inspector(True, 'skip', '', '')
        no_prescan = router_step.PrescanGate(True, '', '', '', '')
        no_scrub = router_step.PlaywrightScrub(True, False, '')
        for target, name, value in (
                (preamble_mod, 'run_preamble', _preamble),
                (phase_mod, 'transition_hook', _hook),
                (sup_mod, 'spawn_phase_worker', _spawn_phase_worker),
                (orchestration, 'finalize_terminal', _finalize),
                (orchestration, 'run_auto_merge', _merge),
                (orchestration, 'run_pr_feedback_check', _feedback),
                (router_step, 'post_spawn', _post_spawn),
                (router_step, 'inspector', lambda *a, **k: skip),
                (router_step, 'retro_check', lambda *a, **k: no_retro),
                (router_step, 'prescan_gate', lambda *a, **k: no_prescan),
                (router_step, 'playwright_scrub', lambda *a, **k: no_scrub),
                (router_step, 'gitnexus_refresh',
                 lambda *a, **k: (h.events.append({'gitnexus_refresh': 'ok'})
                                  or (True, ''))),
                (sup_mod, '_notify_gate_stop', _record('notify_gate_stop')),
                (sup_mod, '_announce_gate_hold_created',
                 _record('announce_gate_hold')),
                (sup_mod, '_notify_gate_held', _record('notify_gate_held')),
                (sup_mod, '_notify_worker_event',
                 _record('notify_worker_event')),
                (sup_mod, '_emit_verify_failed_retrying',
                 lambda tid, attempt, mx: h.events.append(
                     {'verify_failed_retrying': [attempt, mx]})),
                (gate_hold, 'post_gate_hold_comment',
                 lambda *a, **k: True),
                (gate_hold, 'clear_needs_info_on_release',
                 lambda *a, **k: 'absent')):
            stack.enter_context(mock.patch.object(target, name, value))
        self.verdict = ''
        self.feedback = 'STEP_5'

    # ── operations ─────────────────────────────────────────────────────────

    def add(self, *bodies):
        with open(self.log, 'a') as fh:
            for body in bodies:
                fh.write(f'{TS}|{body}\n')

    def queue(self, reason='dispatched'):
        qfile = (self.state_dir
                 / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        with open(qfile, 'a') as fh:
            fh.write(json.dumps({'tid': TID, 'reason': reason,
                                 'queued_at': TS}) + '\n')
        with self.sup._state_lock:
            self.sup._consume_queue_locked()
        self.sup._drain_offlock()

    def gate(self, *codes):
        with open(self.rc, 'a') as fh:
            for code in codes:
                fh.write(f'{code}\n')

    def worker(self, lines=(), verdict='', exit_code=0, ret='',
               result_file=None):
        """The one live worker writes `lines` and exits with `exit_code`;
        its post-spawn records `verdict`."""
        child = self.sup._children.get(TID)
        if child is None:
            # A scenario that expects a worker where fleetd started none.
            # Recorded, and the test refuses a fixture that holds it.
            self.events.append({'no_live_worker': True})
            return
        self.add(*lines)
        if result_file:
            name, text = result_file
            (self.ticket_dir / name).write_text(text)
        if ret:
            gen_file = sup_mod._worker_gen_file(
                str(self.state_dir), TID, child.get('phase', ''),
                child.get('generation', 0))
            Path(gen_file).write_text(json.dumps({'result': ret}))
        self.verdict = verdict
        pid = child['pid']
        with mock.patch.object(self.sup._reaper, 'reap',
                               return_value=[(pid, exit_code, 'exit')]):
            with self.sup._state_lock:
                self.sup._reap_children_locked()
        self.sup._drain_offlock()
        self.verdict = ''

    def hold_pass(self):
        self.sup._hold_reconcile_pass()

    # ── the record ─────────────────────────────────────────────────────────

    def snapshot(self, label, before, printed=''):
        lines = self.log.read_text().splitlines()[before:]
        ran = self.ran.read_text().splitlines()
        self.ran.write_text('')
        position = sup_mod._store_get_position(str(self.state_dir), TID)
        ticket = sup_mod._store_get_ticket(str(self.state_dir), TID) or {}
        files = sorted(
            str(p.relative_to(self.state_dir))
            for p in self.state_dir.rglob('*')
            if p.is_file() and not p.name.endswith(('-wal', '-shm',
                                                    '-journal')))
        step = {
            'op': label,
            'events': self.events,
            'ran': ran,
            'log': [line for line in lines if not line.startswith(TS)],
            'position': ((position or {}).get('position', ''),
                         (position or {}).get('source', '')),
            'held': int(ticket.get('held') or 0),
            'hold_kind': ticket.get('hold_kind') or '',
            'live_worker': (self.sup._children.get(TID) or {}).get(
                'step_id', ''),
            'state_files': files,
            # fleetd's own stdout and stderr lines for the step.
            'printed': [line for line in printed.splitlines()
                        if line.strip()],
        }
        self.events = []
        return json.loads(_norm(json.dumps(step), self.root))


def _run(complexity, script):
    """Run `script` (a list of (label, callable)) and record each step."""
    steps = []
    with Harness(complexity) as h:
        for label, op in script:
            if os.environ.get('CYCLE_TRACE_DEBUG'):
                print(f'-- {label}', file=sys.stderr)
            before = len(h.log.read_text().splitlines())
            out = io.StringIO()
            with redirect_stdout(out), redirect_stderr(out):
                op(h)
            steps.append(h.snapshot(label, before, out.getvalue()))
    return steps


# ── scenarios ──────────────────────────────────────────────────────────────

def _seed(*bodies):
    return lambda h: h.add(*bodies)


def _start(h):
    h.queue()


def _w(lines=(), verdict='', exit_code=0, **kw):
    return lambda h: h.worker(lines, verdict, exit_code, **kw)


def _gate(*codes):
    return lambda h: h.gate(*codes)


def _feedback(route):
    def _fn(h):
        h.feedback = route
    return _fn


APPRAISE = ('APPRAISE|appraise|done|complexity=simple',)
APPRAISE_COMPLEX = ('APPRAISE|appraise|done|complexity=complex',)
EXEC = ('EXEC|create-artifact|done|simple-fix', 'EXEC|exec|done|ok')
EXEC_COMPLEX = ('EXEC|create-artifact|done|openspec', 'EXEC|exec|done|ok')
IMPLEMENT = ('IMPLEMENT|implement|done|ok',)
VERIFY = ('VERIFY|verify|done|PASS',)


def _to_review(appraise, exec_lines, gate_rc=0):
    """Dispatch through appraise, exec and the entry gate to implement."""
    return [
        ('dispatch', _start),
        ('appraise reaped', _w(appraise, 'PASS')),
        ('gate queued', _gate(gate_rc)),
        ('exec reaped', _w(exec_lines, 'PASS')),
    ]


def _tail():
    """Implement, verify, review, maintenance, report."""
    return [
        ('implement reaped', _w(IMPLEMENT, 'PASS')),
        ('verify reaped', _w(VERIFY, 'PASS')),
        ('feedback route STEP_5', _feedback('STEP_5')),
        ('review reaped', _w((), 'PASS')),
        ('document reaped', _w(('MAINTENANCE|document|done|ok',), 'PASS')),
        ('wiki reaped', _w(('MAINTENANCE|wiki|done|ok',), 'PASS')),
    ]


def scenarios():
    # `router`: the mark fleetd's preamble writes for a new ticket, so plan
    # review runs as STEP_2_2. The hold, reapprove and sequence scenarios
    # leave it out: an `inline` ticket never reaches STEP_2_2.
    auto = 'META|autonomy|info|auto'
    semi = 'META|autonomy|info|semi-auto'
    router = 'META|plan-review|info|router'
    return {
        'auto-simple': ('simple', [
            ('seed', _seed(auto, 'META|complexity|info|simple', router)),
        ] + _to_review(APPRAISE, EXEC) + _tail()),
        'auto-complex': ('complex', [
            ('seed', _seed(auto, 'META|complexity|info|complex', router)),
        ] + _to_review(APPRAISE_COMPLEX, EXEC_COMPLEX) + [
            ('plan review passes',
             _w(result_file=('plan-review.md', _REVIEW_PASS),
                ret='PLAN_REVIEW written')),
        ] + _tail()),
        'semi-auto-hold-release': ('complex', [
            ('seed', _seed(semi, 'META|complexity|info|complex')),
        ] + _to_review(APPRAISE_COMPLEX, EXEC_COMPLEX, gate_rc=1) + [
            ('hold pass, still held', lambda h: (h.gate(1), h.hold_pass())),
            ('hold pass, released', lambda h: (h.gate(0), h.hold_pass())),
            ('re-queued', _start),
            ('reconcile reaped clean',
             _w(('GATE|reconcile|done|clean — answers recorded',), 'PASS')),
            ('implement reaped', _w(IMPLEMENT, 'PASS')),
        ]),
        'reapprove': ('complex', [
            ('seed', _seed(auto, 'META|complexity|info|complex')),
        ] + _to_review(APPRAISE_COMPLEX, EXEC_COMPLEX) + [
            ('implement reaped', _w(IMPLEMENT, 'PASS')),
            ('verify reaped', _w(VERIFY, 'PASS')),
            ('review reaped WARN', _w((), 'WARN')),
            ('reapprove passes', _gate(0)),
            ('pr-iterate reaped', _w(('PR-REVIEW|pr-iterate|done|ok',))),
            ('implement reaped again', _w(IMPLEMENT, 'PASS')),
            ('verify reaped again', _w(VERIFY, 'PASS')),
            ('review reaped WARN again', _w((), 'WARN')),
            ('reapprove holds', _gate(1)),
            ('pr-iterate reaped, held', _w(('PR-REVIEW|pr-iterate|done|ok',))),
        ]),
        'plan-review-revise': ('complex', [
            ('seed', _seed(auto, 'META|complexity|info|complex', router)),
            ('dispatch', _start),
            ('appraise reaped', _w(APPRAISE_COMPLEX, 'PASS')),
            ('exec reaped', _w(EXEC_COMPLEX, 'PASS')),
            ('review blocks', _w(result_file=('plan-review.md', _REVIEW_BLOCK),
                                 ret='PLAN_REVIEW written')),
            ('revised exec reaped',
             _w(('EXEC|create-artifact|done|openspec',), 'PASS')),
            ('gate queued', _gate(0)),
            ('review passes', _w(result_file=('plan-review.md', _REVIEW_PASS),
                                 ret='PLAN_REVIEW written')),
        ]),
        'sequence': ('simple', [
            ('seed', _seed(auto, 'META|complexity|info|simple')),
        ] + _to_review(APPRAISE, EXEC) + _tail()[:4] + [
            ('document fails (warn-continue)',
             _w(('MAINTENANCE|document|fail|boom',), '', exit_code=1)),
            ('wiki reaped', _w(('MAINTENANCE|wiki|done|ok',), 'PASS')),
        ]),
        'adoption': ('simple', [
            ('seed', _seed(auto, 'META|complexity|info|simple',
                           *APPRAISE, *EXEC,
                           'GATE|gate|done|auto-approved (simple + auto)')),
            ('dispatch (adopted)', _adopt),
            ('implement reaped', _w(IMPLEMENT, 'PASS')),
        ]),
    }


# The reviewer's result file, in the shape `plan-review.sh done` judges
# (as in test_plan_review_steps.py).
_REVIEW_HEAD = f'# Plan Review\n\n**Ticket:** {TID}\n\n## Findings\n\n'
_REVIEW_TAIL = '\n## Files Read\n\n- tasks.md\n'
_REVIEW_BLOCK = (_REVIEW_HEAD
                 + '### F1 — blocker — migration missing\n**Cites:** tasks.md\n'
                 + '**Problem:** p\n**Recommendation:** r\n' + _REVIEW_TAIL)
_REVIEW_PASS = _REVIEW_HEAD + 'None.\n' + _REVIEW_TAIL


def _adopt(h):
    """First dispatch of a ticket fleetd never saw: `detect-resume.sh`, the
    checkout's real one, decides the position once."""
    real = phase_mod.adopt_position_via_detect_resume

    def _real_lib(tid, project_dir=None, script=None, timeout=60):
        with mock.patch.dict(os.environ,
                             {'CLAUDE_SKILLS_LIB': str(CHECKOUT_LIB)}):
            step, fields = real(tid, project_dir=str(h.root),
                                script=DETECT_RESUME, timeout=timeout)
        h.events.append({'adopted': step,
                         'resume_step': fields.get('RESUME_STEP', '')})
        return step, fields

    with mock.patch.object(phase_mod, 'adopt_position_via_detect_resume',
                           _real_lib):
        h.queue()


def record(only=None):
    """Every scenario's trace (or the one named), as one JSON-ready
    dict."""
    restore = _hermetic.isolate()
    try:
        return {name: _run(complexity, script)
                for name, (complexity, script) in scenarios().items()
                if only is None or name == only}
    finally:
        restore()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--write', action='store_true',
                        help=f'write {FIXTURE.name}; default prints it')
    parser.add_argument('--only', help='one scenario, printed only')
    args = parser.parse_args(argv)
    if args.only:
        args.write = False
    text = json.dumps(record(args.only), indent=1, sort_keys=True) + '\n'
    if args.write:
        FIXTURE.parent.mkdir(parents=True, exist_ok=True)
        FIXTURE.write_text(text)
        print(f'wrote {FIXTURE}')
    else:
        sys.stdout.write(text)
    return 0


if __name__ == '__main__':
    sys.exit(main())
