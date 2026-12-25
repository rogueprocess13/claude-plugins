"""
Regression tests for GitHub #648: fleetd tests must run this checkout's
`flow.sh`, never the developer's installed `~/.claude/skills` copy, and must
write nothing under the `~/.claude/skills` of the home they start with.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_flow_sh_hermetic.py -v

Self-contained on purpose (no shared test helper), so it also fails against
the code from before the fix.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import gate_hold, orchestration  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
CHECKOUT_FLOW_SH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills'
                    / 'ticket-flow' / 'flow.sh')


class _Proc:
    def __init__(self, returncode=0):
        self.returncode = returncode
        self.stdout = ''
        self.stderr = ''


class TestFlowPathWithEmptyHome(unittest.TestCase):
    """With HOME pointed at an empty dir and a scratch lib dir that has no
    sibling `skills/`, the flow.sh the code runs is the checkout's."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        tmp = Path(self._tmp.name)
        (tmp / 'home').mkdir()
        (tmp / 'lib').mkdir()
        self.lib = tmp / 'lib'
        self._env = mock.patch.dict(os.environ, {
            'HOME': str(tmp / 'home'),
            'FLEET_TICKET_FLOW_SH': str(CHECKOUT_FLOW_SH),
        })
        self._env.start()
        self.calls = []
        self.envs = []

        def fake_run(argv, **kwargs):
            self.calls.append(list(argv))
            self.envs.append(dict(kwargs.get('env') or {}))
            return _Proc(0)

        self._run = mock.patch.object(subprocess, 'run', fake_run)
        self._run.start()

        # Table items go through the process-group runner, not
        # `subprocess.run`.
        def fake_script(argv, timeout, env, cwd=None):
            self.calls.append(list(argv))
            self.envs.append(dict(env or {}))
            return _Proc(0)

        self._script = mock.patch.object(orchestration, '_run_script',
                                         fake_script)
        self._script.start()

    def tearDown(self):
        self._run.stop()
        self._script.stop()
        self._env.stop()
        self._tmp.cleanup()

    def _flow_paths(self):
        return [Path(argv[1]) for argv in self.calls
                if len(argv) > 1 and argv[0] == 'bash'
                and argv[1].endswith('flow.sh')]

    def _assert_checkout(self, paths):
        self.assertTrue(paths, 'flow.sh was never run')
        for path in paths:
            self.assertTrue(
                path.resolve().is_relative_to(REPO_ROOT.resolve()),
                f'{path} is not under the checkout {REPO_ROOT}')

    def test_human_hold_comment_runs_the_checkout_flow_sh(self):
        gate_hold.post_human_hold_comment(
            'CRE-9', 'hold-x', 'notes.md#AC-1', [(1, 'q?')],
            lib_dir=self.lib)
        self._assert_checkout(self._flow_paths())

    def test_flow_trigger_runs_the_checkout_flow_sh(self):
        # A trigger goes through the lib's flow-run.sh, which runs the
        # flow.sh named in FLOW_RUN_FLOW_SH (phase-dispatch-complete D4).
        (self.lib / 'flow-run.sh').write_text('#!/usr/bin/env bash\n')
        orchestration.run_flow_trigger(
            {'kind': 'flow_trigger', 'trigger': 'implement-outcome'},
            {'tid': 'CRE-5'}, lib_dir=self.lib)
        named = [Path(env['FLOW_RUN_FLOW_SH']) for argv, env
                 in zip(self.calls, self.envs)
                 if len(argv) > 1 and argv[1].endswith('flow-run.sh')]
        self._assert_checkout(named)


# A flow.sh for the scratch home below: a run of it leaves a file beside it.
_CANARY_FLOW_SH = ('#!/usr/bin/env bash\n'
                   ': > "$(dirname "$0")/ran-$$"\nexit 0\n')


class TestNothingWrittenUnderTheHomeSkills(unittest.TestCase):
    """Running the gate-hold tests leaves the `~/.claude/skills` of the home
    they were started with as it was. The home is a scratch folder that
    holds a `flow.sh`, so the check has something to find on every machine:
    a test that ran the home copy, or wrote beside it, changes the folder."""

    @staticmethod
    def _tree(root):
        seen = {}
        for dirpath, dirs, files in os.walk(root):
            for name in dirs + files:
                path = Path(dirpath) / name
                info = path.lstat()
                seen[str(path.relative_to(root))] = (
                    info.st_mode, info.st_size, info.st_mtime_ns)
        return seen

    def test_gate_hold_suite_leaves_the_home_skills_as_they_were(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp) / 'home'
            skills = home / '.claude' / 'skills'
            for sub in ('ticket-flow/locks', 'lib'):
                (skills / sub).mkdir(parents=True)
            flow = skills / 'ticket-flow' / 'flow.sh'
            flow.write_text(_CANARY_FLOW_SH)
            flow.chmod(0o755)
            before = self._tree(home)
            self.assertIn('.claude/skills/ticket-flow/flow.sh', before)
            env = dict(os.environ)
            env.pop('FLEET_TICKET_FLOW_SH', None)
            env['HOME'] = str(home)
            proc = subprocess.run(
                [sys.executable, '-m', 'pytest', '-q', '-p',
                 'no:cacheprovider',
                 str(Path(__file__).with_name('test_gate_hold.py'))],
                cwd=str(REPO_ROOT), env=env, capture_output=True,
                text=True, timeout=300)
            self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
            self.assertEqual(self._tree(home), before)


if __name__ == '__main__':
    unittest.main()
