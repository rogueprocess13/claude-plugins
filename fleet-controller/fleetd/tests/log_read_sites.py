"""Every converted log reader of the five decision-carrying modules, called
through its production function on fixture logs (control-trust-audit S6).

    python3 fleet-controller/fleetd/tests/log_read_sites.py record

writes `fixtures/log-reads/expected.json`: what each reader returns for each
fixture. It was run once, on the code before the readers were moved to
`worker_file` (plain `open()` and `Path.read_text()`), and the file is
committed. `test_log_reads.py` runs the same calls on today's code and
compares: for honest input (valid UTF-8; LF or CR LF line ends; a last line
with or without a newline; an empty file; no file) a moved reader returns
exactly what the plain read returned, line counts and offsets included.

Record again only on purpose, from a checkout that still has the old
readers: recording from the new code would compare the code with itself.

One answer in the file was changed by hand, with its rule and not with its
read: `supervisor._last_run_id_for_generation` for the second generation
asked on the four `open-*` fixtures (an open run now names its id for a
worker of any generation; it was null).
"""
import contextlib
import io
import json
import os
import sys
import tempfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import gate_hold  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
from fleetd import pusher  # noqa: E402
from fleetd import supervisor as sup  # noqa: E402

TID = 'TST-1'
EXPECTED = Path(__file__).resolve().parent / 'fixtures' / 'log-reads' / \
    'expected.json'

_DONE = [
    '2026-01-01T00:00:00Z|META|schema|info|1',
    '2026-01-01T00:00:01Z|META|run-id|info|{"run_id": "TST-1-r1", "gen": 3}',
    '2026-01-01T00:00:02Z|META|autonomy|info|auto',
    '2026-01-01T00:00:03Z|APPRAISE|appraise|start|',
    '2026-01-01T00:00:04Z|META|tokens|info|APPRAISE:100/20/3|elapsed_ms=5',
    '2026-01-01T00:00:05Z|APPRAISE|appraise|done|ok',
    '2026-01-01T00:00:06Z|META|human-hold|info|{"parse_status": "ok", '
    '"reason": "a café question", "blocks": "x", "questions": []}',
    '2026-01-01T00:00:07Z|META|gate-held|info|held',
    '2026-01-01T00:00:08Z|META|gate-fetch-probe|fail|one',
    '2026-01-01T00:00:09Z|META|gate-fetch-probe|fail|two',
    '2026-01-01T00:00:10Z|GATE|gate|fail|held: complex',
    '2026-01-01T00:00:11Z|META|human-hold-released|info|r',
    '2026-01-01T00:00:12Z|GATE|gate|done|auto-approved',
    '2026-01-01T00:00:13Z|META|gate-stop|fail|SOME_CODE — hold H1',
    '2026-01-01T00:00:14Z|META|tokens|info|IMPLEMENT:7/8/9',
    '2026-01-01T00:00:15Z|VERIFY|verify|fail|attempt 1',
    '2026-01-01T00:00:16Z|VERIFY|verify|done|PASS',
    '2026-01-01T00:00:17Z|PR-REVIEW|pr-review|done|OK',
    '2026-01-01T00:00:18Z|META|outcome-label|info|Smooth',
    '2026-01-01T00:00:19Z|PR-REVIEW|checkout-pr|done|42',
    '2026-01-01T00:00:20Z|META|branch-context|info|a|b',
    '2026-01-01T00:00:21Z|META|planner-feedback|info|'
    '{"confidence_actual": 0.5}',
    '2026-01-01T00:00:22Z|META|outcome|info|done: ok',
    '2026-01-01T00:00:23Z|META|worker-exit|done|code=0',
]
# A run that is still open: no outcome, an open phase bracket, a hold.
_OPEN = _DONE[:10] + [
    '',
    '2026-01-01T00:00:30Z|IMPLEMENT|implement|start|',
]
# A form feed inside a message: `splitlines()` splits there, a file loop
# does not. Each reader keeps the form it had.
_FEED = _DONE[:5] + ['2026-01-01T00:00:40Z|META|note|info|a\x0cb'] + _DONE[5:]

_OUTBOX = [
    '{"seq": 1, "tid": "TST-1", "event": "gate-held", '
    '"data": {"reason": "complex"}, "idem": "a"}',
    '',
    'not json',
    '{"seq": 2, "tid": "TST-1", "event": "gate-released", "data": {}}',
    '{"seq": 3, "tid": "TST-1", "event": "gate-held", '
    '"data": {"reason": "complex"}, "idem": "b"}',
    '{"seq": 4, "tid": "TST-1", "event": "pr-opened", "data": {"n": "é"}}',
]
_ACTIVITY = ['2026-01-01T00:00:03Z|Bash|x', '', 'junk',
             '2026-01-01T00:00:09Z|Read|y']
_HEARTBEAT = ['2026-01-01T00:00:03Z|phase|start|ok|m|d',
              '2026-01-01T00:00:04Z|fallback|worktree-env|warn|m|d',
              '2026-01-01T00:00:05Z|fallback|something-else|warn|m|d']
_CTL = ['reset 1', 'close 2']
_ENV = ['export REPOS_ROOT="/srv/a b"', 'export X="q\\"r"', 'junk line']


def _join(lines, end, final):
    text = end.join(lines)
    return (text + end if final and lines else text).encode('utf-8')


def fixtures():
    """{name: {file kind: bytes or None (no file)}}."""
    out = {}
    for base, lines in (('done', _DONE), ('open', _OPEN), ('feed', _FEED)):
        for end_name, end in (('lf', '\n'), ('crlf', '\r\n')):
            for fin_name, final in (('nl', True), ('nonl', False)):
                out[f'{base}-{end_name}-{fin_name}'] = {
                    'log': _join(lines, end, final),
                    'outbox': _join(_OUTBOX, end, final),
                    'activity': _join(_ACTIVITY, end, final),
                    'heartbeat': _join(_HEARTBEAT, end, final),
                    'ctl': _join(_CTL, end, final),
                    'env': _join(_ENV, end, final),
                }
    out['empty'] = {k: b'' for k in
                    ('log', 'outbox', 'activity', 'heartbeat', 'ctl', 'env')}
    out['absent'] = {k: None for k in
                     ('log', 'outbox', 'activity', 'heartbeat', 'ctl', 'env')}
    return out


_NAMES = {'log': f'{TID}-pipeline.log', 'outbox': f'{TID}-outbox.jsonl',
          'activity': f'{TID}-activity.log', 'heartbeat': f'{TID}-hb.log',
          'ctl': f'{TID}-pipeline.log.verify-ctl', 'env': f'{TID}-env.sh'}


def lay_out(directory, files):
    """Write one fixture's files into `directory`; return {kind: path}."""
    paths = {}
    for kind, name in _NAMES.items():
        path = Path(directory) / name
        if path.is_symlink() or path.exists():
            path.unlink()
        if files.get(kind) is not None:
            path.write_bytes(files[kind])
        paths[kind] = path
    return paths


def _plain_lines(path):
    """The read the supervisor's methods made before the move."""
    try:
        return Path(path).read_text().splitlines() if path else []
    except OSError:
        return []


def _lines(path):
    helper = getattr(sup, '_log_lines', None)
    return helper(str(path)) if helper else _plain_lines(str(path))


def _gate_lib(directory):
    """A gate-check.sh that keeps a copy of the seeded scratch log."""
    lib = Path(directory) / 'gatelib'
    lib.mkdir(exist_ok=True)
    (lib / 'gate-check.sh').write_text(
        '#!/usr/bin/env bash\n'
        'cat "$2" > "$(dirname "$0")/seed.copy"\n'
        'printf \'%s\\n\' "2026-01-01T00:01:00Z|GATE|gate|done|probe" >> "$2"\n'
        'exit 0\n')
    return lib


def _minted(tid, value):
    return 'MINTED' if (isinstance(value, str)
                        and value.startswith(f'{tid}-20')
                        and value.endswith(f'-{os.getpid()}')) else value


def _gate_probe(directory, log):
    lib = _gate_lib(directory)
    code, lines = gate_hold._run_gate_probe(
        TID, 'entry', lib_dir=str(lib), log_file=str(log))
    seed = (lib / 'seed.copy').read_bytes().decode('utf-8', 'replace')
    return [code, lines, seed]


def sites(directory, paths):
    """[(label, call)]: each call returns a JSON-able value."""
    d, log = str(directory), str(paths['log'])
    hb, env = str(paths['heartbeat']), str(paths['env'])
    table = phase_dispatch.DispatchTable.load()

    def counters():
        got = phase_dispatch.resolve_loop_counters(
            _lines(log), phase_dispatch.read_verify_ctl(log))
        return repr(got)

    def retro():
        got = phase_dispatch.needs_retro(table, log, hb)
        return [got.needed, list(got.reasons), got.drift_detected]

    def offset_slice():
        # The scoping contract: lines after the offset taken before a fork.
        return _lines(log)[sup._count_log_lines(log):]

    return [
        ('supervisor._sum_tokens', lambda: sup._sum_tokens(log)),
        ('supervisor._read_confidence_actual',
         lambda: sup._read_confidence_actual(log)),
        ('supervisor._count_log_lines', lambda: sup._count_log_lines(log)),
        ('supervisor._last_run_id_for_generation',
         lambda: [sup._last_run_id_for_generation(d, TID, g)
                  for g in (3, 4)]),
        ('supervisor._open_run_id',
         lambda: _minted(TID, sup._open_run_id(d, TID, 3))),
        ('supervisor._log_reached_terminal',
         lambda: sup._log_reached_terminal(d, TID)),
        ('supervisor._find_unreleased_human_hold',
         lambda: sup._find_unreleased_human_hold(d, TID)),
        ('supervisor._find_unreleased_gate_hold',
         lambda: sup._find_unreleased_gate_hold(d, TID)),
        ('supervisor._foreign_run_for_tid',
         lambda: list(sup._foreign_run_for_tid(d, TID))[:3]),
        ('supervisor log lines (every Supervisor method)',
         lambda: _lines(log)),
        ('supervisor loop counters', counters),
        ('supervisor offset slice', offset_slice),
        ('phase_dispatch.last_activity_epoch',
         lambda: phase_dispatch.last_activity_epoch(str(paths['activity']))),
        ('phase_dispatch._parse_env_file',
         lambda: phase_dispatch._parse_env_file(env)),
        ('phase_dispatch.read_verify_ctl',
         lambda: phase_dispatch.read_verify_ctl(log)),
        ('phase_dispatch.needs_retro', retro),
        ('gate_hold._run_gate_probe', lambda: _gate_probe(d, log)),
        ('gate_hold._gate_stop_recorded_for_hold',
         lambda: [gate_hold._gate_stop_recorded_for_hold(log, h, at)
                  for h, at in (('H1', ''), ('H1', '2027'), ('H2', ''))]),
        ('gate_hold._gate_passed_since_hold',
         lambda: [gate_hold._gate_passed_since_hold(
             log, at, now='2026-06-01T00:00:00Z')
             for at in ('2026-01-01T00:00:00Z', '2026-01-01T00:00:13Z')]),
        ('gate_hold._count_gate_fetch_probe_attempts',
         lambda: gate_hold._count_gate_fetch_probe_attempts(log)),
        ('orchestration._last_log_msg',
         lambda: [orchestration._last_log_msg(log, n) for n in (
             '|META|outcome-label|info|', '|PR-REVIEW|checkout-pr|done|',
             '|META|branch-context|info|', '|nothing|')]),
        ('orchestration._log_text', lambda: orchestration._log_text(log)),
        ('pusher._read_outbox_entries',
         lambda: [pusher._read_outbox_entries(d, TID, n) for n in (0, 2)]),
        ('pusher._outbox_tail_seq', lambda: pusher._outbox_tail_seq(d, TID)),
    ]


@contextlib.contextmanager
def clean_env():
    """No log-dir, control-dir or script-root setting: the state directory
    is the log directory, as in an ordinary deployment."""
    drop = ('FLEET_PIPELINE_LOG_DIR', 'REPOS_ROOT', 'FLEET_CONTROL_STATE_DIR',
            'FLEET_WORKER_EXCHANGE_DIR', 'FLEET_SCRIPT_ROOT',
            'FLEET_LOG_READ_LIMIT_MB', 'CLAUDE_PROJECT_DIR')
    env = {k: v for k, v in os.environ.items() if k not in drop}
    with mock.patch.dict(os.environ, env, clear=True):
        yield


def run_all():
    """{fixture: {label: value}} for today's code."""
    out = {}
    with clean_env(), tempfile.TemporaryDirectory() as tmp, \
            contextlib.redirect_stderr(io.StringIO()):
        for name, files in sorted(fixtures().items()):
            directory = Path(tmp) / name
            directory.mkdir()
            paths = lay_out(directory, files)
            out[name] = {label: json.loads(json.dumps(call()))
                         for label, call in sites(directory, paths)}
    return out


def main(argv):
    if argv[1:] != ['record']:
        print(__doc__)
        return 2
    EXPECTED.parent.mkdir(parents=True, exist_ok=True)
    EXPECTED.write_text(
        json.dumps(run_all(), indent=1, sort_keys=True, ensure_ascii=True)
        + '\n')
    print(f'recorded {EXPECTED}')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
