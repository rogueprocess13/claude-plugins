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
_REPO = _PLUGIN_ROOT.parent

_CONSTANTS = {subprocess.PIPE: 'PIPE', subprocess.DEVNULL: 'DEVNULL',
              subprocess.STDOUT: 'STDOUT'}
_STREAMS = ('stdin', 'stdout', 'stderr')
_RETURN_FILE_RE = re.compile(r'fleetd-return-([A-Z]+-[0-9]+)-[^/]*\.txt')


class _Recorder:
    def __init__(self, tags):
        self.calls = []
        self._tags = tags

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
        return subprocess.CompletedProcess(argv, 0, stdout='', stderr='')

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


BASE_ENV = {'PATH': '/usr/bin:/bin', 'LANG': 'C', 'MARKER': 'from-fleetd'}


def record_all(extra_env=None, strict=True):
    """{site: [call, ...]} for every site, in the fixed environment
    `BASE_ENV` plus `extra_env`, with `HOME` a scratch folder. `strict`
    False leaves `FLEETD_HELPER_STRICT` out, as fleetd itself runs."""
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
            for name, call in _sites(real_tmp):
                rec = _Recorder(tags)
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


def record_scenarios():
    """The environments the fixture holds: no `CLAUDE_SKILLS_LIB`; one
    inherited from fleetd's own environment; one set to the empty string;
    and the first again without the tests' strict switch."""
    return {
        'plain': record_all(),
        'skills-lib-inherited': record_all(
            {'CLAUDE_SKILLS_LIB': '/inherited/skills/lib'}),
        'skills-lib-empty': record_all({'CLAUDE_SKILLS_LIB': ''}),
        'no-strict': record_all(strict=False),
    }


def main(argv):
    data = record_scenarios()
    text = json.dumps(data, indent=1, sort_keys=True) + '\n'
    if '--write' in argv:
        FIXTURE.parent.mkdir(parents=True, exist_ok=True)
        FIXTURE.write_text(text)
        print(f'wrote {FIXTURE}')
        return 0
    sys.stdout.write(text)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
