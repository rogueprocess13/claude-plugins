"""
fleetd's sites of the environment-branch lookup (environment-branches,
design inventory rows 23 to 26): the preamble's TICKET_ENV field, the branch
record's `ext` (`{'env', 'source'}`), `facts.verify_pr`, the control live
read (`orchestration._control_live_skip`) and the set merge (the "different
bases" refusal and the argv of `pr-set-merge.sh --control`).

Each case says what an empty REPO_ENV_BRANCHES gives too: exactly today's
answer.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_env_branches_sites.py -v
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import preamble  # noqa: E402

ENV = 'cloud-config=local:demo:uat'
SHA = 'a' * 40
SHA2 = 'b' * 40


def _env(value):
    return mock.patch.dict(os.environ, {'REPO_ENV_BRANCHES': value})


def _line(fields):
    return '2026-12-24T00:00:00Z|META|branch-context|info|' + fields


class PreambleField(unittest.TestCase):
    def test_ticket_env_is_a_result_field(self):
        self.assertIn('TICKET_ENV', preamble._RESULT_FIELDS)


class BranchRecordExt(unittest.TestCase):
    NEW = _line('base=develop;integration=;source=default;ticket=feat/T-1;'
                'uat-policy=per-ticket;merge-policy=;env=demo')
    OLD = _line('base=develop;integration=;source=default;ticket=feat/T-1;'
                'uat-policy=per-ticket;merge-policy=')

    def test_line_with_env(self):
        self.assertEqual(facts.branch_lines_ext([self.NEW]),
                         ({'env': 'demo', 'source': 'default'},) * 2)
        # The v1 record itself is unchanged.
        self.assertEqual(facts.branch_lines([self.NEW])[0],
                         {'ticket': 'feat/T-1', 'base': 'develop',
                          'integration': ''})

    def test_older_line_has_no_ext(self):
        self.assertEqual(facts.branch_lines_ext([self.OLD]), (None, None))
        self.assertEqual(facts.branch_lines_ext([self.OLD, self.NEW]),
                         (None, {'env': 'demo', 'source': 'default'}))

    def test_gather(self):
        obs = facts.gather([self.NEW])
        self.assertEqual(obs['branch_first_ext'],
                         {'env': 'demo', 'source': 'default'})
        obs = facts.gather([self.OLD])
        self.assertNotIn('branch_first_ext', obs)
        self.assertNotIn('branch_last_ext', obs)
        obs = facts.gather([], preamble_branch={
            'ticket': 'feat/T-1', 'base': 'develop', 'integration': ''},
            preamble_branch_ext={'env': '', 'source': 'default'})
        self.assertEqual(obs['branch_preamble_ext'],
                         {'env': '', 'source': 'default'})

    def test_fact_note_ext(self):
        note = {'ticket': 'T-1', 'fact': facts.FACT_BRANCH,
                'value': {'ticket': 'feat/T-1', 'base': 'develop',
                          'integration': ''},
                'from': None, 'source': 'first-sight', 'generation': None,
                'position': None, 'epoch': 0, 'intent': '0' * 32}
        self.assertTrue(facts.fact_ext_ok(note))
        self.assertTrue(facts.fact_ext_ok(dict(
            note, branch_ext={'env': 'demo', 'source': 'default'})))
        self.assertFalse(facts.fact_ext_ok(dict(
            note, branch_ext={'env': 'demo'})))
        self.assertFalse(facts.fact_ext_ok(dict(
            note, branch_ext={'env': 'a b', 'source': 'default'})))


class VerifyPr(unittest.TestCase):
    RECORD = {'ticket': 'feat/T-1', 'base': 'develop', 'integration': ''}
    EXT = {'env': '', 'source': 'default'}

    def _verify(self, repo, base, ext=EXT, record=RECORD):
        def read(r, n, timeout):
            return {'head': 'feat/T-1', 'base': base, 'cross': False,
                    'state': 'OPEN', 'oid': SHA}
        return facts.verify_pr(repo, 7, record, read=read, ext=ext).code

    def test_environment_repo_into_its_work_branch(self):
        with _env(ENV):
            self.assertEqual(self._verify('acme/cloud-config', 'local'),
                             facts.PR_VERIFIED)
            self.assertEqual(self._verify('acme/cloud-config', 'develop'),
                             facts.PR_UNKNOWN)
            self.assertEqual(self._verify('acme/bom', 'develop'),
                             facts.PR_VERIFIED)
            self.assertEqual(self._verify('acme/bom', 'local'),
                             facts.PR_UNKNOWN)

    def test_environment_ticket(self):
        with _env(ENV):
            ext = {'env': 'demo', 'source': 'default'}
            self.assertEqual(self._verify('acme/cloud-config', 'demo', ext),
                             facts.PR_VERIFIED)
            self.assertEqual(self._verify('acme/cloud-config', 'local', ext),
                             facts.PR_UNKNOWN)

    def test_record_without_ext_also_allows_base(self):
        with _env(ENV):
            for base in ('local', 'develop'):
                self.assertEqual(
                    self._verify('acme/cloud-config', base, ext=None),
                    facts.PR_VERIFIED, base)

    def test_empty_setting_is_today(self):
        for value in ('', 'cloud-config=local'):
            with _env(value):
                self.assertEqual(self._verify('acme/cloud-config', 'develop'),
                                 facts.PR_VERIFIED)
                self.assertEqual(self._verify('acme/cloud-config', 'local'),
                                 facts.PR_UNKNOWN)


def _inputs(**over):
    base = dict(
        tid='T-1', log_file='/nowhere/x-pipeline.log', requested='auto',
        mode='auto', merge_policy='', integration_branch='',
        complexity='simple', complex_allowed=False, outcome='Smooth',
        review_terminal='done|OK — fine', route_verdict='OK',
        route_source='phase-result', pr_raw='12', ticket_branch='feat/T-1',
        repo='acme/cloud-config', live=None, sources={})
    base.update(over)
    return orchestration.MergeInputs(**base)


class ControlLiveSkip(unittest.TestCase):
    CONTROL = {'loaded': True, 'branch': 'feat/T-1', 'integration': '',
               'base': 'develop', 'epoch_since': '2026-12-01T00:00:00Z',
               'branch_ext': {'env': '', 'source': 'default'}}

    def _skip(self, repo, base, control=CONTROL):
        live = {'head': 'feat/T-1', 'state': 'OPEN', 'base': base,
                'cross': False, 'merged_at': '', 'oid': SHA}
        decision = orchestration._control_live_skip(
            _inputs(repo=repo, live=live, control=dict(control)))
        return decision.code if decision else ''

    def test_per_repo(self):
        with _env(ENV):
            self.assertEqual(self._skip('acme/cloud-config', 'local'), '')
            self.assertEqual(self._skip('acme/cloud-config', 'develop'),
                             orchestration.PR_BASE_MISMATCH)
            self.assertEqual(self._skip('acme/bom', 'develop'), '')
            self.assertEqual(self._skip('acme/bom', 'local'),
                             orchestration.PR_BASE_MISMATCH)

    def test_no_ext_allows_base(self):
        control = dict(self.CONTROL, branch_ext=None)
        with _env(ENV):
            self.assertEqual(self._skip('acme/cloud-config', 'develop',
                                        control), '')
            self.assertEqual(self._skip('acme/cloud-config', 'local',
                                        control), '')

    def test_empty_setting_is_today(self):
        with _env(''):
            self.assertEqual(self._skip('acme/cloud-config', 'develop'), '')
            self.assertEqual(self._skip('acme/cloud-config', 'local'),
                             orchestration.PR_BASE_MISMATCH)

    def test_control_bases_sorted(self):
        control = dict(self.CONTROL, integration='epic/x', branch_ext=None)
        with _env(''):
            self.assertEqual(orchestration.control_bases('acme/bom', control),
                             ['develop', 'epic/x'])


class SetMerge(unittest.TestCase):
    """`_merge_set` with every judged pull request passing: what it asks
    `_check_set` and whether it refuses for different bases."""

    def _run(self, value, lives, control=None):
        pairs = [(repo, n) for repo, n, _ in lives]
        by = {(repo, n): base for repo, n, base in lives}
        seen = {}

        def judge(ctx, one, decision, timeout):
            live = {'head': 'feat/T-1', 'state': 'OPEN',
                    'base': by[(one.repo, one.pr_raw)], 'cross': False,
                    'oid': SHA}
            return (orchestration.MergeDecision(orchestration.MERGE, '', ''),
                    one._replace(live=live))

        def check(ctx, inputs, pairs, lib, base):
            seen['base'] = base
            return [(r, n, SHA, by[(r, n)]) for r, n in pairs], '', ''

        with tempfile.TemporaryDirectory() as tmp, _env(value), \
                mock.patch.object(orchestration, '_judge_live', judge), \
                mock.patch.object(orchestration, '_check_set', check), \
                mock.patch.object(orchestration, '_held_before_merge',
                                  lambda ctx, inputs: None), \
                mock.patch.object(orchestration, 'superseded_reason',
                                  lambda ctx: ''), \
                mock.patch.object(orchestration, '_merge_checked',
                                  lambda *a: ''):
            log = Path(tmp) / 'T-1-pipeline.log'
            log.write_text('')
            inputs = _inputs(repo=pairs[0][0], pr_raw=pairs[0][1],
                             log_file=str(log), control=control)
            result = orchestration._merge_set({}, inputs, pairs, Path(tmp),
                                              30)
            return result, seen.get('base'), log.read_text()

    MIXED = [('acme/bom', '12', 'develop'), ('acme/cloud-config', '7', 'local')]

    def test_mixed_set_is_judged_per_repo(self):
        result, base, text = self._run(ENV, self.MIXED)
        self.assertEqual(result.status, orchestration.OK, text)
        self.assertEqual(base, 'develop')
        self.assertIn('|META|pr-merged|info|acme/cloud-config#7', text)

    def test_empty_setting_refuses_different_bases_as_today(self):
        result, base, text = self._run('', self.MIXED)
        self.assertNotEqual(result.status, orchestration.OK)
        self.assertIn('different bases', text)
        self.assertIsNone(base)

    def test_other_repos_must_still_agree(self):
        lives = self.MIXED + [('acme/api', '3', 'main')]
        result, _, text = self._run(ENV, lives)
        self.assertNotEqual(result.status, orchestration.OK)
        self.assertIn('different bases', text)


class CheckSetArgv(unittest.TestCase):
    def _argv(self, control):
        calls = []

        def run(helper_id, args, **kw):
            calls.append(args)
            return subprocess.CompletedProcess(args, 3, 'SET_RESULT=blocked\n'
                                               'SET_REASON=x\n', '')
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / 'pr-set-merge.sh').write_text('')
            with mock.patch.object(orchestration._helper, 'run_helper', run):
                orchestration._check_set(
                    {}, _inputs(control=control),
                    [('acme/bom', '12'), ('acme/cloud-config', '7')],
                    Path(tmp), 'develop')
        return calls[0]

    def test_env_and_source_passed_with_ext(self):
        argv = self._argv({'branch_ext': {'env': 'demo', 'source': 'default'}})
        i = argv.index('--env')
        self.assertEqual(argv[i:i + 4], ['--env', 'demo', '--source',
                                         'default'])
        self.assertEqual(argv[argv.index('--base') + 1], 'develop')
        self.assertEqual(argv[-1], 'T-1')

    def test_no_ext_no_options(self):
        for control in (None, {'branch_ext': None}):
            argv = self._argv(control)
            self.assertNotIn('--env', argv)
            self.assertNotIn('--source', argv)


if __name__ == '__main__':
    unittest.main()
