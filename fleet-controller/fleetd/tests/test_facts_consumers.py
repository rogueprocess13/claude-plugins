"""control-recorded-facts slice 3: what fleetd gives the consumers of its
facts.

- `Recorder.gate` answers at once, before the next spawn (T52): `policy`
  (and the facts file says so before the call returns), `human`,
  `mismatch`, or None before the ledger was read.
- A person's manifest approval: `human-observed` and one `approval-observed`
  note, or `human` when the ledger holds the person's terminal decision.
- `last_spawn_step`, `past_gate`, `ensure_file` before the first read.
- `_gate_reconcile_held(strict=True)`: no clean line in the bracket holds.
- The person-side switch file: written at start, removed at stop, only our
  own; never written with the flag off.
- An adopted position past the gate is lowered (D7).
- Where a person's shell finds the ledger: Python, the bash twin and
  fleetd's own state directory agree (parity), and the env-check answer.

Not a security boundary (one Linux user). No network, no model.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_facts_flag as cff  # noqa: E402
from fleetd import control_state  # noqa: E402
from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import phase_dispatch as pd  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import terminal_decision as td  # noqa: E402
from fleetd.tests import test_facts as tf  # noqa: E402
from fleetd.tests.test_facts_supervisor import FactsHarness  # noqa: E402
from fleetd.tests.test_terminal_decision import Pty  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
LIB = REPO / 'ticket-auto-pipeline' / 'lib'
FLEET_LIB = REPO / 'fleet-controller' / 'lib'
TID = tf.TID
_line = tf._line


def _loaded(env, mode='auto'):
    rec = env.recorder()
    rec.first_dispatch(TID, 1, env.obs(
        [_line(f'META|autonomy|info|{mode}')], whole=True))
    rec.drain_once()
    return rec


class GateAnswer(unittest.TestCase):

    def test_policy_answer_and_file_before_the_drain(self):
        env = tf._Env(self)
        rec = _loaded(env)
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'policy')
        # Written by the call itself: the spawn that follows reads it.
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')

    def test_no_answer_for_a_failed_gate_or_before_the_ledger_is_read(self):
        env = tf._Env(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        self.assertIsNone(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()))
        rec.drain_once()
        self.assertIsNone(
            rec.gate(TID, 'entry-gate', 1, 2, 'STEP_2_5', env.obs()))

    def test_ensure_file_says_unavailable_before_the_first_read(self):
        env = tf._Env(self)
        rec = env.recorder()
        self.assertTrue(rec.ensure_file(TID))
        self.assertEqual(env.facts_file()['CONTROL_FACTS_STATE'],
                         f.STATE_UNAVAILABLE)

    def test_mismatch_when_a_person_is_needed_and_only_policy_stands(self):
        env = tf._Env(self, complexity='complex')
        rec = _loaded(env, 'semi-auto')
        env.gated(rec)
        rec.drain_once()
        env.write_notes('simple')
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'mismatch')
        self.assertNotIn(env.facts_file().get('CONTROL_APPROVAL'),
                         ('policy', 'human', 'human-observed'))

    def test_human_observed_then_a_note(self):
        env = tf._Env(self, complexity='complex')
        rec = _loaded(env, 'semi-auto')
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'human'}
        self.assertEqual(
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs()),
            'human')
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                         f.HUMAN_OBSERVED)
        rec.drain_once()
        notes = env.notes_of(f.TOPIC_APPROVAL_OBSERVED)
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['ticket'], TID)
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'],
                         f.HUMAN_OBSERVED)

    def test_a_terminal_decision_for_the_plan_makes_it_human(self):
        env = tf._Env(self, complexity='complex')
        rec = _loaded(env, 'semi-auto')
        pty = Pty(self)
        sources = f.plan_sources(TID, str(env.repos))
        made = td.decide(
            lg.Ledger(str(env.ledger_dir), log=lambda line: None), TID,
            'plan-approval',
            lambda: td.cid.compute(TID, 'plan-approval', 'plan-v1', sources),
            td.PLAN_QUESTION, td.PLAN_OPTIONS, 'approve', environ={},
            opener=pty.opener)
        self.assertTrue(made.ok, (made.code, made.detail))
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'human'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], f.HUMAN)
        self.assertEqual(env.notes_of(f.TOPIC_APPROVAL_OBSERVED), [])


class Positions(unittest.TestCase):

    def test_past_gate(self):
        for pos in ('STEP_4', 'STEP_4_5', 'STEP_5', 'STEP_5#1', 'STEP_5_5',
                    'STEP_6', 'PR_ITERATE'):
            self.assertTrue(f.past_gate(pos), pos)
        for pos in ('', None, 'STEP_1', 'STEP_2_5', 'STEP_3', 'STEP_3_5',
                    'STEP_40', 'done'):
            self.assertFalse(f.past_gate(pos), pos)

    def test_last_spawn_step_is_the_highest_generation(self):
        env = tf._Env(self)
        rec = _loaded(env)
        self.assertIsNone(rec.last_spawn_step(TID))
        rec.spawned(TID, 'STEP_2', 2)
        rec.spawned(TID, 'STEP_4', 3)
        self.assertEqual(rec.last_spawn_step(TID), 'STEP_4')
        rec.drain_once()
        self.assertEqual(rec.last_spawn_step(TID), 'STEP_4')

    def test_strict_reconcile_holds_without_a_clean_line(self):
        held = ['2026|GATE|reconcile|done|cycle#1|held: 1 open']
        clean = ['2026|GATE|reconcile|done|clean — answers recorded']
        self.assertFalse(pd._gate_reconcile_held([]))
        self.assertTrue(pd._gate_reconcile_held([], strict=True))
        self.assertTrue(pd._gate_reconcile_held(held, strict=True))
        self.assertFalse(pd._gate_reconcile_held(clean, strict=True))


class Switch(unittest.TestCase):

    def _complexity(self):
        from fleetd.tests import _cycle_trace as ct
        return ct.scenarios()['auto-simple'][0]

    def test_written_at_start_removed_at_stop(self):
        with FactsHarness(self._complexity()) as h:
            path = control_state.path('facts-switch', str(h.state_dir))
            text = path.read_text()
            self.assertIn(f'FLEETD_PID={os.getpid()}\n', text)
            self.assertRegex(text, r'FLEETD_START=[0-9]+\n')
            h.sup.control_facts_stop()
            self.assertFalse(path.exists())

    def test_another_fleetd_s_file_is_left(self):
        with FactsHarness(self._complexity()) as h:
            path = control_state.path('facts-switch', str(h.state_dir))
            path.write_text('FLEETD_PID=1\nFLEETD_START=5\n')
            h.sup.control_facts_stop()
            self.assertEqual(path.read_text(),
                             'FLEETD_PID=1\nFLEETD_START=5\n')

    def test_flag_off_writes_no_switch(self):
        with FactsHarness(self._complexity(), flag=False) as h:
            self.assertIsNone(h.rec)
            self.assertFalse(control_state.path(
                'facts-switch', str(h.state_dir)).exists())

    def test_adopted_past_the_gate_is_lowered(self):
        with FactsHarness(self._complexity()) as h:
            with mock.patch.object(sup_mod, '_store_record_position') as rp:
                self.assertEqual(h.sup._facts_lower_adopted(TID, 'STEP_5'),
                                 'STEP_3')
                self.assertEqual(h.sup._facts_lower_adopted(TID, 'STEP_2'),
                                 'STEP_2')
            self.assertEqual(rp.call_count, 1)
        with FactsHarness(self._complexity(), flag=False) as h:
            self.assertEqual(h.sup._facts_lower_adopted(TID, 'STEP_5'),
                             'STEP_5')


class NeverInherited(unittest.TestCase):

    def test_facts_dir_only_from_fleetd_s_own_value(self):
        from fleetd import spawn_backend as sb
        from fleetd import worker_env as we
        inherited = {'PATH': '/usr/bin', 'FLEET_CONTROL_FACTS_DIR': '/stale'}
        for mode in (we.MODE_INHERIT, we.MODE_ALLOWLIST):
            with self.subTest(mode=mode):
                env = we.build_env(sb.KIND_WORKER, mode, inherited, {}, None)
                self.assertNotIn('FLEET_CONTROL_FACTS_DIR', env)
                env = we.build_env(sb.KIND_WORKER, mode, inherited,
                                   {'FLEET_CONTROL_FACTS_DIR': '/ctl/f'},
                                   None)
                self.assertEqual(env['FLEET_CONTROL_FACTS_DIR'], '/ctl/f')
                env = we.build_env(sb.KIND_SIDECAR, mode, inherited, {},
                                   None)
                self.assertNotIn('FLEET_CONTROL_FACTS_DIR', env)


def _bash_root(env, repos):
    out = subprocess.run(
        ['bash', '-c', 'source "$1"; control_facts_control_root "$2"', '_',
         str(LIB / 'control-facts.sh'), repos],
        env={'PATH': '/usr/bin:/bin', **env}, capture_output=True, text=True)
    return out.stdout.strip() if out.returncode == 0 else None


def _fleet_config_root(env, repos):
    out = subprocess.run(
        ['bash', '-c', 'source "$1"; _fleet_control_dir "$2"', '_',
         str(FLEET_LIB / 'fleet-config.sh'), repos],
        env={'PATH': '/usr/bin:/bin', 'HOME': '/nonexistent', **env},
        capture_output=True, text=True)
    return out.stdout.strip().splitlines()[-1] if out.returncode == 0 \
        and out.stdout.strip() else None


class LedgerResolution(unittest.TestCase):
    """The person-side rule, the bash twin, fleetd's own state directory
    (run from REPOS_ROOT) and fleet-config.sh give one control root."""

    CASES = (
        {},
        {'FLEET_STATE_DIR': '/srv/state'},
        {'FLEET_CONTROL_STATE_DIR': '/srv/control/'},
        {'FLEET_CONTROL_STATE_DIR': '/srv/control',
         'FLEET_STATE_DIR': '/srv/state'},
    )

    def test_parity(self):
        repos = '/srv/tickets'
        for env in self.CASES:
            with self.subTest(env=env):
                py = td.state_dir(env, repos)
                self.assertEqual(str(py), _bash_root(env, repos))
                with mock.patch.dict(os.environ, env, clear=True), \
                        mock.patch.object(sup_mod, 'FLEET_STATE_DIR',
                                          env.get('FLEET_STATE_DIR', '')), \
                        mock.patch.object(sup_mod, 'DEFAULT_WORKSPACE',
                                          repos):
                    self.assertEqual(str(sup_mod._resolve_state_dir())
                                     .rstrip('/'), str(py))
                fc = _fleet_config_root(env, repos)
                if fc is not None:
                    self.assertEqual(fc.rstrip('/'), str(py))
                self.assertEqual(
                    td.ledger_root(env, repos),
                    control_state.path('ledger', str(py), env))
        # FLEETD_WORKSPACE: fleetd's own default when FLEET_STATE_DIR is
        # unset; the person's shell and the bash twin read it too.
        env = {'FLEETD_WORKSPACE': '/srv/ws'}
        self.assertEqual(str(td.state_dir(env, repos)), '/srv/ws')
        self.assertEqual(_bash_root(env, repos), '/srv/ws')

    def test_relative_control_dir_finds_nothing(self):
        env = {'FLEET_CONTROL_STATE_DIR': 'rel'}
        self.assertIsNone(td.state_dir(env, '/r'))
        self.assertIsNone(_bash_root(env, '/r'))
        self.assertIsNone(td.ledger_root(env, '/r'))

    def test_env_check_answer(self):
        state, _detail = cff.ledger_path_state(
            {'REPOS_ROOT': '/srv/t'}, cwd='/srv/t')
        self.assertEqual(state, 'ok')
        state, detail = cff.ledger_path_state(
            {'REPOS_ROOT': '/srv/t', 'FLEET_STATE_DIR': '/srv/s'})
        self.assertEqual(state, 'warn')
        self.assertIn('FLEET_STATE_DIR=/srv/s', detail)
        state, _detail = cff.ledger_path_state(
            {'FLEET_CONTROL_STATE_DIR': 'rel'})
        self.assertEqual(state, 'unknown')

    def test_cli_is_silent_with_no_ledger(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = subprocess.run(
                [sys.executable, str(Path(td.__file__)), 'plan-approval',
                 '--ticket', TID, '--repos-root', tmp],
                env={'PATH': '/usr/bin:/bin'}, capture_output=True,
                text=True, stdin=subprocess.DEVNULL)
        self.assertEqual((out.returncode, out.stdout, out.stderr),
                         (0, '', ''))


if __name__ == '__main__':
    unittest.main()
