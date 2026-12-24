"""One fixed run of everything slice E2a of control-enforcement touched in a
shared function, for the test that a fleetd that is not managed does what it
did before (`test_enforce_guard.py`, `fixtures/enforce-guard-unmanaged.json`).
No ledger, no worker, no network, a fixed clock. To record it again, run this
file with the base version's `fleet-controller` folder as its argument.

`merges` was recorded again for merge-at-reviewed-commit (pipeline 0.226.0,
fleet 0.142.0), which changes the merge on purpose: the live read asks the
head commit, every merge is bound to it (`--match-head-commit`, never
`--auto`) after its checks passed. The log records the review of that
head and base (`META|pr-reviewed`), so a merge is the normal one, with no
warn line.
"""

import io
import itertools
import json
import os
import random
import sys
import tempfile
import time
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

TID = 'TST-7'
NOW = 1796724000.0
CODES = ('STOPPING', 'LIMIT_REACHED', 'SPAWNER_UNREACHABLE',
         'EARLIER_START_OPEN', 'EXECUTABLE_REFUSED', 'ENV_REFUSED',
         'WORKER_PROGRAM_NOT_FOUND', 'EXCHANGE_NAME_TAKEN',
         'EXCHANGE_NOT_READY', 'SPAWNER_BAD_REPLY')
OID = 'c' * 40
LIVE = json.dumps({'headRefName': 'feat', 'state': 'OPEN',
                   'baseRefName': 'main', 'isCrossRepository': False,
                   'headRefOid': OID})
DEFER = ('META|pr-auto-merge|skip|PR_UNVERIFIED: x, not auto-merging',
         'META|pr-auto-merge|skip|DIRECTIVE_CHANGED: x, not auto-merging',
         'META|pr-auto-merge|info|deferred: x',
         'META|pr-auto-merge|done|12')


def _iso(at):
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(at))


def _holds(spawn_hold, path):
    """The list of held starts: the rows, the notices, the file."""
    out = {}
    for code in CODES:
        clock = [NOW]
        holds = spawn_hold.SpawnHolds(path, False, now=lambda: clock[0])
        steps = []
        for step in (0, 30, 61, 400, 1000, 2000):
            clock[0] = NOW + step
            if not holds.waits(TID):
                holds.refused(TID, code, 'a-detail')
            steps.append([holds.waits(TID), holds.health(),
                          holds.due_notices()])
        holds.save()
        row = json.loads(Path(path).read_text())
        row.pop('pid')
        out[code] = [steps, row]
        os.unlink(path)
    return out


def _ages(sup_mod):
    """When a deferral began, for many runs of merge notes."""
    pick = random.Random(7)
    out = []
    for length in range(1, 8):
        for _ in range(40):
            notes = [{'line': pick.choice(DEFER),
                      'generation': pick.choice((1, 1, 1, 2)),
                      'at': _iso(NOW + 60 * n)} for n in range(length)]
            out.append([sup_mod._merge_defer_run_first(notes, 1),
                        sup_mod._merge_defer_run_first(notes, 1, True),
                        sup_mod._merge_defer_run_last(notes, 1)])
    return out


def _merges(orchestration, root):
    """`run_auto_merge` with and without a recorder: results and lines."""
    class Faulted:
        def faulted_unread(self):
            return True

    class Loading:
        def faulted_unread(self):
            return False

        def merge_facts(self, tid):
            return None

        def verify_for_use(self, *_a, **_kw):
            return 'PR_UNVERIFIED', None

    out = []
    table = itertools.product(
        (None, Faulted, Loading), ('auto', 'semi-auto', 'manual'),
        ('simple', 'complex'), (False, True))
    for number, (facts, mode, cls, retry) in enumerate(table):
        log = root / f'{number}.log'
        log.write_text(
            f'{_iso(NOW)}|META|autonomy|info|{mode}\n'
            f'{_iso(NOW)}|META|outcome-label|info|Smooth\n'
            f'{_iso(NOW)}|PR-REVIEW|find-pr|start|Finding PR\n'
            f'{_iso(NOW)}|META|pr-reviewed|info|acme/web#12 {OID} main\n'
            f'{_iso(NOW)}|PR-REVIEW|checkout-pr|done|12\n'
            f'{_iso(NOW)}|META|branch-context|info|ticket=feat;base=main\n')
        ctx = {'tid': TID, 'LOG_FILE': str(log), 'autonomy': mode,
               'complexity': cls, 'merge_policy': '',
               'integration_branch': '', 'env': {}, 'generation': 3}
        if facts is not None:
            ctx['control_facts'] = facts()
        if retry:
            ctx['merge_retry'] = True
        called = []
        with mock.patch.object(
                orchestration, '_gh',
                lambda args, *_a, **_kw: called.append(args) or (
                    f'{OID} main' if '--jq' in args else LIVE)), \
                mock.patch.object(orchestration, 'epic_checks',
                                  lambda *_a, **_kw: ('', '')), \
                mock.patch.object(
                    orchestration, '_review_route',
                    lambda *_a: ('OK', 'phase-result')), \
                mock.patch.object(orchestration, '_review_terminal',
                                  lambda *_a: 'done|OK'), \
                mock.patch.object(orchestration, '_pr_repo',
                                  lambda *_a: ('one', 'acme/web')):
            result = orchestration.run_auto_merge({'kind': 'auto_merge'}, ctx)
        out.append([list(result), called,
                    [line.split('|', 1)[1]
                     for line in log.read_text().splitlines()[6:]]])
    return out


def _parks(sup_mod, root):
    """A parked step and a start that failed, as the files have them."""
    state = root / 'state'
    state.mkdir()
    sup = sup_mod.Supervisor(state_dir=str(state),
                             pidfile=str(state / 'f.pid'), spawn_enabled=True)
    out = []
    refused = sup_mod._spawner_client.SpawnerError('LIMIT_REACHED', 'x')
    for exc in (refused, sup_mod.SpawnError('y'), OSError('z')):
        got = sup._phase_spawn_failed_locked(TID, 'STEP_5', exc,
                                             sequence_index=1)
        queue = state / 'fleet-default-spawn-queue.jsonl'
        rows = [json.loads(line) for line in
                (queue.read_text().splitlines() if queue.exists() else [])]
        for row in rows:
            row['timestamp'] = bool(row['timestamp'])
        out.append([got, rows, sup_mod._store_get_position(str(state), TID)])
        if queue.exists():
            queue.unlink()
    sup._spawn_hold_pass()
    out.append(sup._health_state.get('spawn_held'))
    out.append(sup._self_check_blocks())
    out.append(sorted(sup._post_dispatch_ctx(TID, {'log_file': 'x'})))
    return out


def _polls(sup_mod, root):
    """The merge poll: what it starts, and with which of fleetd's names."""
    class Faulted:
        def faulted_unread(self):
            return True

    class Loading:
        def faulted_unread(self):
            return False

        def __getattr__(self, name):
            return lambda *_a, **_kw: None

    lib, state = root / 'lib', root / 'poll'
    lib.mkdir()
    state.mkdir()
    (lib / 'merge-poll.sh').write_text('')
    out = []
    with mock.patch.dict(os.environ, {'CLAUDE_SKILLS_LIB': str(lib)}):
        sup = sup_mod.Supervisor(state_dir=str(state),
                                 pidfile=str(state / 'f.pid'),
                                 spawn_enabled=True)
        for facts in (None, Faulted, Loading):
            sup._facts = facts() if facts else None
            with mock.patch.object(sup_mod._helper, 'run_helper') as ran:
                sup._merge_poll_sweep()
            out.append([[list(call.args), call.kwargs['timeout'], {
                name: value for name, value in call.kwargs['env'].items()
                if name.startswith(('MERGE_POLL', 'RUNS_FILE',
                                    'FLEET_CONTROL'))}]
                for call in ran.call_args_list])
    return out


def trace():
    from fleetd import orchestration, spawn_hold
    from fleetd import supervisor as sup_mod
    with ExitStack() as stack, tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        stack.enter_context(mock.patch.dict(os.environ, {
            'REPOS_ROOT': str(root), 'FLEET_PIPELINE_LOG_DIR': str(root),
            'TICKET_TMP_DIR': str(root)}))
        stack.enter_context(redirect_stdout(io.StringIO()))
        stack.enter_context(redirect_stderr(io.StringIO()))
        got = {'holds': _holds(spawn_hold,
                               str(root / 'hold.json')),
               'ages': _ages(sup_mod),
               'merges': _merges(orchestration, root),
               'parks': _parks(sup_mod, root),
               'polls': _polls(sup_mod, root)}
        text = json.dumps(got).replace(str(root), '@DIR@')
    return json.loads(text)


if __name__ == '__main__':
    sys.path.insert(0, sys.argv[1])
    print(json.dumps(trace(), indent=1, sort_keys=True))
