"""GitHub #1089: lines written after a finished run's outcome line.

A finished ticket keeps getting lines after `META|outcome` (tokens, model,
verifier-result, trigger-def, MAINTENANCE steps, log notes). The terminal
classifier must read such a log as finished, in bash
(`fleet_ticket_terminal_state`, the authority) and in its Python mirror
(`_log_reached_terminal`). Only a new run (`META|run-id`, a pipeline phase
line) or a later gate-held, gate-stop or dead-letter marker takes the
outcome's place. Each case is asked of both sides, so they cannot drift.

The same table holds the outcome texts the two sides must class alike, such
as `stopped: exit <n>` (not finished: gate-stopped).
"""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import supervisor as sup  # noqa: E402

LIB = Path(__file__).resolve().parent.parent.parent / 'lib'
TID = 'TST-1089'
T = '2026-12-24T10:00:00Z'

DONE = f'{T}|META|outcome|info|completed: STEP_6'
RUN = [f'{T}|META|run-id|info|{{"run_id":"r1"}}',
       f'{T}|APPRAISE|appraise|start|investigating']

# (name, lines, bash state, python terminal)
CASES = [
    ('outcome then tokens', RUN + [DONE, f'{T}|META|tokens|info|in=1 out=2'],
     'done', True),
    ('outcome then maintenance done',
     RUN + [DONE, f'{T}|MAINTENANCE|maintenance|done|clean'], 'done', True),
    ('outcome then trigger-def',
     RUN + [DONE, f'{T}|META|trigger-def|info|uat-pass'], 'done', True),
    ('outcome then every bookkeeping kind', RUN + [
        DONE,
        f'{T}|META|model|info|claude-opus',
        f'{T}|META|cache-tokens|info|read=1',
        f'{T}|META|verifier-result|info|PASS',
        f'{T}|MAINTENANCE|wiki-verify|done|ok',
        f'{T}|MAINTENANCE|retro|skip|not needed',
        f'{T}|MAINTENANCE|prescan|skip|fresh',
        f'{T}|META|log-misroute|warn|x',
        f'{T}|META|worker-exit|done|code=0',
    ], 'done', True),
    ('outcome then a new run', RUN + [DONE] + RUN, 'incomplete', False),
    ('outcome then a new run-id only',
     RUN + [DONE, RUN[0], f'{T}|META|autonomy|info|auto'],
     'incomplete', False),
    ('outcome then a new run that ends', RUN + [DONE] + RUN + [DONE],
     'done', True),
    ('held outcome then maintenance',
     RUN + [f'{T}|META|outcome|info|held: gate',
            f'{T}|MAINTENANCE|maintenance|done|clean'], 'gate-held', False),
    ('gate-stop outcome then tokens',
     RUN + [f'{T}|META|gate-stop|fail|ZERO_AC',
            f'{T}|META|outcome|info|stopped: gate-stop ZERO_AC',
            f'{T}|META|tokens|info|in=1'], 'gate-stopped', False),
    ('kill outcome then dead-letter',
     RUN + [f'{T}|META|outcome|info|stopped: fleet-kill (SIGTERM)',
            f'{T}|META|dead-letter|warn|reason=restart-cap'], 'done', True),
    ('outcome then gate-held marker',
     RUN + [DONE, f'{T}|META|gate-held|info|waiting'], 'gate-held', False),
    ('old gate-stop, later completed run, then maintenance', RUN + [
        f'{T}|META|gate-stop|fail|ZERO_AC',
        f'{T}|META|outcome|info|stopped: gate-stop ZERO_AC',
    ] + RUN + [DONE, f'{T}|MAINTENANCE|maintenance|done|clean'],
     'done', True),
    # A run that ended on a non-zero exit code with no gate-stop of its own
    # (pipeline-finalize.sh: `stopped: exit <n>`) is not finished. It is the
    # gate-stopped class: resumed only under an explicit epic scope.
    ('exit outcome', RUN + [f'{T}|META|outcome|info|stopped: exit 1'],
     'gate-stopped', False),
    ('exit outcome then tokens',
     RUN + [f'{T}|META|outcome|info|stopped: exit 2',
            f'{T}|META|tokens|info|in=1'], 'gate-stopped', False),
    ('old gate-stop, later run that ended on an exit code', RUN + [
        f'{T}|META|gate-stop|fail|ZERO_AC',
        f'{T}|META|outcome|info|stopped: gate-stop ZERO_AC',
    ] + RUN + [f'{T}|META|outcome|info|stopped: exit 1'],
     'gate-stopped', False),
    ('exit outcome, later completed run',
     RUN + [f'{T}|META|outcome|info|stopped: exit 1'] + RUN + [DONE],
     'done', True),
    ('exit outcome then dead-letter',
     RUN + [f'{T}|META|outcome|info|stopped: exit 1',
            f'{T}|META|dead-letter|warn|reason=restart-cap'], 'done', True),
    # A gate-stop line counts from the last run-id line on: a later run
    # that crashed, or was killed, is not held by an earlier run's stop.
    ('old gate-stop, later run that crashed', RUN + [
        f'{T}|META|gate-stop|fail|ZERO_AC',
        f'{T}|META|outcome|info|stopped: gate-stop ZERO_AC',
    ] + RUN + [f'{T}|IMPLEMENT|implement|start|'], 'incomplete', False),
    ('old gate-stop, later run that was killed', RUN + [
        f'{T}|META|gate-stop|fail|ZERO_AC',
        f'{T}|META|outcome|info|stopped: gate-stop ZERO_AC',
    ] + RUN + [f'{T}|META|outcome|info|stopped: fleet-kill (SIGTERM)'],
     'incomplete', False),
    ('gate-stop of the current run, no outcome', RUN + [
        f'{T}|META|outcome|info|stopped: exit 1',
    ] + RUN + [f'{T}|META|gate-stop|fail|ZERO_AC'], 'gate-stopped', False),
    ('gate-stop of the current run, then killed', RUN + [DONE] + RUN + [
        f'{T}|META|gate-stop|fail|ZERO_AC',
        f'{T}|META|outcome|info|stopped: fleet-kill (SIGTERM)',
    ], 'gate-stopped', False),
    ('gate-stop in a log with no run-id line', [
        f'{T}|APPRAISE|appraise|start|investigating',
        f'{T}|META|gate-stop|fail|ZERO_AC',
        f'{T}|APPRAISE|appraise|fail|x',
    ], 'gate-stopped', False),
    # A torn write or a cut message leaves a byte that is not text on the
    # gate-stop line, or elsewhere in the log: the line still counts.
    ('gate-stop of the current run with a NUL byte on its line', RUN + [
        f'{T}|META|outcome|info|stopped: exit 1',
    ] + RUN + [f'{T}|META|gate-stop|fail|ZERO_AC \x00\x00 cut'.encode()],
     'gate-stopped', False),
    ('gate-stop of the current run with a cut UTF-8 character, then killed',
     RUN + [DONE] + RUN + [
         f'{T}|META|gate-stop|fail|ZERO_AC — caf'.encode() + b'\xc3',
         f'{T}|META|outcome|info|stopped: fleet-kill (SIGTERM)',
     ], 'gate-stopped', False),
    ('old gate-stop, a NUL byte in the later run that crashed', RUN + [
        f'{T}|META|gate-stop|fail|ZERO_AC',
        f'{T}|META|outcome|info|stopped: gate-stop ZERO_AC',
    ] + RUN + [f'{T}|IMPLEMENT|implement|start|a\x00b'.encode()],
     'incomplete', False),
    ('outcome before a tail window of bookkeeping',
     RUN + [DONE] + [f'{T}|META|tokens|info|in={i} out={i}'
                     for i in range(20000)], 'done', True),
]


class TrailingLinesAfterOutcome(unittest.TestCase):

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir, True)
        env = {k: v for k, v in os.environ.items()
               if k not in ('REPOS_ROOT', 'FLEET_PIPELINE_LOG_DIR',
                            'FLEET_CONTROL_STATE_DIR')}
        env['FLEET_PIPELINE_LOG_DIR'] = str(self.dir)
        self.env = env
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.log = self.dir / f'{TID}-pipeline.log'

    def _bash(self):
        out = subprocess.run(
            ['bash', '-c',
             'source "$1/fleet-reconcile.sh" >/dev/null 2>&1; '
             'fleet_ticket_terminal_state "$2" "$3"',
             'bash', str(LIB), TID, str(self.log)],
            capture_output=True, text=True, env=self.env, timeout=60,
            check=False)
        return out.stdout.strip()

    def test_cases(self):
        for name, lines, bash_state, py_terminal in CASES:
            with self.subTest(name):
                self.log.write_bytes(b''.join(
                    (ln if isinstance(ln, bytes) else ln.encode()) + b'\n'
                    for ln in lines))
                for locale in ('C', 'C.UTF-8'):
                    self.env['LC_ALL'] = locale
                    self.assertEqual(self._bash(), bash_state, locale)
                self.assertEqual(
                    sup._log_reached_terminal(str(self.dir), TID),
                    py_terminal)
                if bash_state != 'done':
                    # The control hold's direct re-queue leaves alone what
                    # the reconcile would not resume by itself, and takes
                    # what it would.
                    self.assertEqual(
                        sup._log_parked_for_person(str(self.dir), TID),
                        bash_state in ('gate-stopped', 'gate-held'))


if __name__ == '__main__':
    unittest.main()
