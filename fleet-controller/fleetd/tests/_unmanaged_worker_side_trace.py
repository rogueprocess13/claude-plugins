"""One fixed run of everything slice E3 of control-enforcement touched in a
shared function, for the test that a fleetd that is not managed does and says
what it did before (`test_enforce_worker_side.py`,
`fixtures/enforce-worker-side-unmanaged.json`). No worker, no network. To
record it again, run this file with the base version's `fleet-controller`
folder as its argument (its `ticket-auto-pipeline` beside it).
"""

import io
import json
import os
import re
import subprocess
import sys
import tempfile
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

TID = 'TST-1'
RECORD = {'present': True, 'extra': {}, 'sha256': 'a' * 64,
          'fields': {'branch': 'epic/x', 'merge_policy': 'manual',
                     'uat_policy': 'per-ticket'}}

# Every message that fleet-notify.sh sends to a person.
NOTIFY = r'''
cd "$2" || exit 1
source "$1/lib/fleet-notify.sh"
fleet_slack_post() { printf 'SLACK %s\n%s\n' "$1" "$3"; }
said=$2/said
save_comment() { printf 'COMMENT %s\n%s\n' "$1" "$2" >>"$said"; }
printf '%s\n' '2026-01-01T00:00:00Z|META|human-hold|waiting|{"parse_status":"ok","reason":"r","blocks":"b","questions":[{"id":1,"text":"Which?"}]}' >"$2/TST-1-pipeline.log"
fleet_notify_hold TST-1 "$2" created
FLEET_HOLD_ESCALATE_HOURS=0 fleet_notify_hold TST-1 "$2" escalate 2026-01-01T00:00:00Z
for code in REGRESSION_RISK_UNACKNOWLEDGED OTHER; do
  for detail in reason=unacknowledged reason=record-failed; do
    _fleet_gate_stop_next_step TST-1 $code "$detail"
    _fleet_gate_stop_comment TST-1 "$2" $code "$detail" "$code$detail" 2>&1
  done
done
fleet_notify_gate_held TST-1 "$2" hold-1 'A reason.'
cat "$said"
'''


def notify(fleet, managed=None):
    """What a person reads. `managed`: the status `fleet_managed` has, else
    it is the script's own."""
    with tempfile.TemporaryDirectory() as tmp:
        script = NOTIFY
        if managed is not None:
            script = script.replace('fleet_slack_post()', (
                'source "$1/lib/fleet-config.sh"\n'
                'fleet_managed() { return ' + str(managed) + '; }\n'
                'fleet_slack_post()'), 1)
        env = {k: v for k, v in os.environ.items()
               if k in ('PATH', 'LANG')}
        got = subprocess.run(
            ['bash', '-c', script, '-', str(fleet), tmp],
            env={**env, 'HOME': tmp, 'REPOS_ROOT': tmp,
                 'FLEET_PIPELINE_LOG_DIR': tmp},
            capture_output=True, text=True, timeout=60)
        return re.sub(r'for \d+h', 'for Nh',
                      (got.stdout + got.stderr).replace(tmp, '@DIR@'))


def _flow(orchestration):
    """The command line of a flow trigger."""
    ran = []

    def run(args, *a, **k):
        ran.append(args[2:])
        return subprocess.CompletedProcess(args, 0, 'FLOW_RC=0\n', '')
    with tempfile.TemporaryDirectory() as tmp:
        for name in ('flow-run.sh', 'flow.sh'):
            (Path(tmp) / name).write_text('')
        with mock.patch.object(orchestration, '_run_script', run), \
                mock.patch.object(orchestration, '_flow_script',
                                  lambda lib: Path(tmp) / 'flow.sh'):
            for item in ({'trigger': 'a'},
                         {'trigger': 'b', 'data': {'k': 'v'}}):
                for ctx in ({'tid': TID}, {'tid': TID, 'LOG_FILE': '/l',
                                           'generation': 3,
                                           'FLEET_STATE_DIR': '/s'}):
                    orchestration.run_flow_trigger(
                        item, {**ctx, 'env': {}}, lib_dir=tmp)
    return ran


def _dispatch(harness, deployment):
    """From the start to the implement step, with the gate's order, the
    facts file, notes.md and the worker's environment."""
    from fleetd import supervisor as sup_mod
    from fleetd.tests import _cycle_trace as ct
    out, prompts, envs = [], [], []
    build, real = sup_mod._build_worker_env, sup_mod.spawn_worker

    def env_of(*a, **k):
        env = build(*a, **k)
        envs.append({n: v for n, v in env.items() if 'CONTROL' in n
                     or 'EXCHANGE' in n})
        return env

    def spawn(*a, **k):
        prompts.append(k.get('prompt'))
        return real(*a, **k)
    with harness('simple') as h, \
            mock.patch.object(sup_mod, '_build_worker_env', env_of), \
            mock.patch.object(sup_mod, 'spawn_worker', spawn):
        if deployment is not None:
            h.sup._deployment = deployment
        h.sup._notify_control = lambda *a, **k: True
        h.add('META|autonomy|info|auto', 'META|complexity|info|simple')
        h.drain()
        h.queue()
        for lines in (ct.APPRAISE, ct.EXEC, ct.IMPLEMENT):
            h.worker(lines, 'PASS')
            out.append([h.ran.read_text().splitlines(), h.facts_file(),
                        (h.ticket_dir / 'notes.md').read_text()])
        out += [h.events, prompts, envs, sorted(
            str(p.relative_to(h.root)) for p in h.state_dir.rglob('*')
            if p.is_file() and not p.name.endswith(
                ('-wal', '-shm', '-journal')))]
    return out


def trace(fleet):
    from fleetd import assurance, facts, gate_hold, orchestration
    from fleetd import supervisor as sup_mod
    from fleetd.tests.test_facts_supervisor import FactsHarness
    two_user = assurance.Deployment(assurance.TRUSTED, True, False, {}, '')
    said = []
    with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
        one = _dispatch(FactsHarness, None)
        two = _dispatch(FactsHarness, two_user)
        with mock.patch.object(
                gate_hold, 'post_gate_hold_comment',
                lambda *a, **k: said.append(['comment', a, k])), \
                mock.patch.object(
                    sup_mod, '_notify_gate_held',
                    lambda *a, **k: said.append(['slack', a, k])), \
                mock.patch.object(sup_mod, '_gate_hold_question',
                                  lambda *a: ''):
            sup_mod._announce_gate_hold_created('/l', '/s', TID, 'h',
                                                'complex-ticket')
    got = {
        'render': [facts.render(None, facts.STATE_OK),
                   facts.render(facts.TicketFacts(), facts.STATE_OK, rev=3,
                                generation=2, position='STEP_4',
                                running=True)],
        'directive': facts._directive_hold_text(
            'TST-9', {'present': False, 'fields': {}, 'extra': {}}, RECORD,
            [TID]),
        'comment': [gate_hold.gate_hold_comment_body(TID, 'h', 'manual-mode'),
                    gate_hold.gate_hold_comment_body(
                        TID, 'h', 'complex-ticket', question='Why?')],
        'announced': said,
        'flow': _flow(orchestration),
        'dispatch': one,
        'notify': notify(fleet),
    }
    text = re.sub(r'(/[^/" ]+)*/fleetd-cycle-trace-[A-Za-z0-9_]+', '@DIR@',
                  json.dumps(got, sort_keys=True))
    text = re.sub(r'20\d\d-\d\d-\d\dT[0-9:.]+Z', '@TIME@', text)
    got = json.loads(text)
    same = re.sub(r'(/[^/" ]+)*/fleetd-cycle-trace-[A-Za-z0-9_]+', '@DIR@',
                  json.dumps(two, sort_keys=True))
    got['two-user'] = ('the same' if json.loads(re.sub(
        r'20\d\d-\d\d-\d\dT[0-9:.]+Z', '@TIME@', same)) == got['dispatch']
        else json.loads(same))
    return got


if __name__ == '__main__':
    sys.path.insert(0, sys.argv[1])
    print(json.dumps(trace(Path(sys.argv[1])), indent=0, sort_keys=True))
