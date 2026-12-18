"""GitHub #942: where a ticket resumes after fleetd's probe releases a hold.

A ticket held at the entry gate, then approved by a person, must pass
through gate reconcile (`STEP_3_5`) once before IMPLEMENT, whoever releases
the hold. When fleetd's gate-hold probe (`gate_hold.reconcile_hold`) finds
the entry gate passing, it appends the gate's own lines to the pipeline log,
and those include the pass line `GATE|gate|done|...`. These tests run the
real `detect-resume.sh` on that log, and read the position fleetd's phase
dispatch resumes at (the hold row's stored position).

The probe here is a stand-in that returns the line the real entry gate
writes for a complex ticket a person approved in semi-auto mode
(`gate-check.sh`, Check 2.8b). The real gate reads the tracker, which no
test may reach.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import gate_hold  # noqa: E402
from fleetd.phase_dispatch import DispatchTable  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
PIPELINE = REPO_ROOT / 'ticket-auto-pipeline'
LIB_DIR = PIPELINE / 'lib'
DETECT_SH = PIPELINE / 'skills' / 'ticket-detect-resume' / 'detect-resume.sh'
TABLE_PATH = PIPELINE / 'skills' / 'ticket-flow' / 'dispatch-table.json'

TID = 'GHP-1'
T = '2026-12-18T10:00:0'
# The line `gate-check.sh --mode entry` writes when a complex ticket in
# semi-auto mode has a person's approval of the current plan (Check 2.8b).
PROBE_PASS_LINE = (f'{T}5Z|GATE|gate|done|'
                   'auto-approved (complex + semi-auto + approved)')


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


@unittest.skipUnless(shutil.which('jq'), 'jq is required')
class ProbeReleaseResumeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix='gh942-'))
        self.repos = self.tmp / 'repos'
        self.logs = self.tmp / 'logs'
        self.logs.mkdir()
        tdir = (self.repos / '.ticket-auto' / 'initiatives' / 'INIT-1'
                / 'tickets' / TID / 'planner')
        tdir.mkdir(parents=True)
        index = self.repos / '.ticket-auto' / 'initiatives' / '_index'
        index.mkdir(parents=True)
        (index / f'{TID}.initiative').write_text('INIT-1\n')
        (self.tmp / f'{TID}--test').mkdir()
        (self.tmp / f'{TID}--test' / 'simple-fix.md').write_text(
            '# Fix\n- [ ] change it\n')
        # A person's approval, bound to the plan as it stands.
        binding = subprocess.run(
            ['bash', str(LIB_DIR / 'plan-binding.sh'), 'compute', TID],
            cwd=self.tmp, env=self._env(), capture_output=True, text=True,
            check=True).stdout
        manifest = subprocess.run(
            ['jq', '-nc', '--argjson', 'r', binding,
             '{type:"bug",initiative:"INIT-1",blocked_by:[],dispatch:false,'
             'stage:"Ready",approved:true,approval_provenance:"human",'
             'approved_plan:($r + {recorded_at:"2026-12-18T10:00:04Z"})}'],
            capture_output=True, text=True, check=True).stdout
        (tdir / 'manifest.json').write_text(manifest)
        self.log = self.logs / f'{TID}-pipeline.log'

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _env(self):
        env = dict(os.environ)
        for key in ('CLAUDE_CODE_SESSION_ID', 'FLEET_WORKER_PID',
                    'FLEET_GENERATION', 'FLEET_CONTROL_STATE_DIR'):
            env.pop(key, None)
        env.update({'REPOS_ROOT': str(self.repos),
                    'FLEET_PIPELINE_LOG_DIR': str(self.logs),
                    'TICKET_TMP_DIR': str(self.tmp / 'scratch'),
                    'FLEET_FENCE_ENFORCE': 'false',
                    'FLEET_BOARD_DRIVERS': 'none'})
        return env

    def _write_log(self, *lines):
        self.log.write_text('\n'.join((
            f'{T}0Z|META|schema|info|1',
            f'{T}1Z|META|autonomy|info|semi-auto',
            f'{T}2Z|APPRAISE|appraise|done|complexity=complex',
            *lines)) + '\n')

    def _resume_step(self):
        out = subprocess.run(['bash', str(DETECT_SH), TID], cwd=self.tmp,
                             env=self._env(), capture_output=True, text=True,
                             timeout=60).stdout
        for line in out.splitlines():
            key, _, value = line.strip().partition(':')
            if key == 'RESUME_STEP':
                return value.strip()
        self.fail(f'no RESUME_STEP in detect-resume output:\n{out}')

    def _probe_release(self):
        row = {'hold_kind': 'gate', 'hold_id': 'h-942', 'hold_generation': 1,
               'reconcile_cycle': 0, 'position': 'STEP_3_5',
               'held_at': '2026-12-18T10:00:03Z',
               'hold_reason': 'complex-ticket'}

        def probe(tid, hb_log_file='', lib_dir=None, log_file=''):
            return gate_hold.GATE_ENTRY_PASS, [PROBE_PASS_LINE]

        decision = gate_hold.reconcile_hold(
            DispatchTable.load(TABLE_PATH), TID, row, str(self.log),
            entry_gate=probe)
        self.assertEqual(decision.action, gate_hold.RELEASE)
        self.assertIn('|GATE|gate|done|', self.log.read_text())
        return decision

    def test_held_and_approved_resumes_at_reconcile_before_the_probe(self):
        self._write_log(f'{T}3Z|GATE|gate|fail|held: complex ticket')
        self.assertEqual(self._resume_step(), 'STEP_3_5')

    def test_probe_release_still_resumes_at_reconcile(self):
        """The manual router after a probe release (detect-resume.sh)."""
        self._write_log(f'{T}3Z|GATE|gate|fail|held: complex ticket')
        self._probe_release()
        self.assertEqual(self._resume_step(), 'STEP_3_5')

    def test_reconcile_hold_after_the_probe_stays_held(self):
        """Probe pass, STEP_3_5, reconcile holds on a new question and
        `re-claim` clears the approval: the hold stands, never STEP_4."""
        self._write_log(f'{T}3Z|GATE|gate|fail|held: complex ticket')
        self._probe_release()
        self.assertEqual(self._resume_step(), 'STEP_3_5')
        with self.log.open('a') as fh:
            fh.write(f'{T}6Z|GATE|reconcile|done|cycle#1|held: '
                     '1 question still open\n')
        manifest = next(self.repos.rglob('planner/manifest.json'))
        data = json.loads(manifest.read_text())
        data.update({'approved': False, 'approval_provenance': None})
        manifest.write_text(json.dumps(data))
        # GATE_HELD with no approval resolves to GATE_STILL_HELD.
        self.assertEqual(self._resume_step(), 'GATE_STILL_HELD')

    def test_phase_dispatch_resumes_at_the_rows_position(self):
        """fleetd's phase dispatch resumes at the hold row's stored position
        (`STEP_3_5`, `_create_phase_dispatch_hold`); the release keeps it."""
        self._write_log(f'{T}3Z|GATE|gate|fail|held: complex ticket')
        self.assertEqual(self._probe_release().position, 'STEP_3_5')

    def test_gate_passed_with_no_hold_skips_reconcile(self):
        self._write_log(PROBE_PASS_LINE)
        self.assertEqual(self._resume_step(), 'STEP_4')

    def test_reconcile_done_after_the_probe_goes_to_implement(self):
        self._write_log(f'{T}3Z|GATE|gate|fail|held: complex ticket')
        self._probe_release()
        with self.log.open('a') as fh:
            fh.write(f'{T}6Z|GATE|reconcile|done|clean — answers recorded\n')
        self.assertEqual(self._resume_step(), 'STEP_4')


if __name__ == '__main__':
    unittest.main()
