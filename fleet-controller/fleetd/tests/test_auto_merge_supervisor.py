"""After a PR review, through the supervisor (phase-dispatch-complete,
slices 5 to 7): the auto-merge, the feedback check, the terminal lines fleetd
writes, and where all of it runs.

The pipeline's own scripts run for real (`phase-route.sh`, `autonomy.sh`,
`manifest-read.sh`, `spawn-helper.sh`, `router-step.sh pr-feedback-check`);
only `gh` is a stub on `PATH`, which answers from one JSON file and records
its calls. No worker is forked and nothing leaves the machine.

The merge-rule table (`lib/tests/fixtures/merge-rule/table.tsv`) is asked of
the reap path here, row by row. `test_orchestration.py` asks it of
`run_auto_merge` and `lib/tests/test-pr-merge-gate.sh` of the two bash copies.

Kept out of `test_supervisor.py`, which is not to grow.
"""

import contextlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import post_dispatch  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402
from fleetd.tests import _merge_rule  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
              / 'dispatch-table.json')
TID = 'TEST-7'
LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'

_GH = '''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "@CALLS@"
if [ -n "${GITHUB_PERSONAL_ACCESS_TOKEN:-}" ]; then echo github >> "@SEEN@"; fi
if [ -n "${LINEAR_API_KEY:-}" ]; then echo tracker >> "@SEEN@"; fi
filter=""
prev=""
for a in "$@"; do
  [ "$prev" != --jq ] || filter="$a"
  prev="$a"
done
case "$1 $2" in
"auth status") exit 0 ;;
"api user") echo pipeline-bot; exit 0 ;;
"pr view")
  [ ! -e "@FAIL@" ] || exit 1
  # `@PR@.<repo name>` holds what differs for a pull request of that repo.
  own="@PR@.${5##*/}"
  [ "$4" = --repo ] && [ -e "$own" ] || own=/dev/null
  jq -s --arg sha "$(printf '%040d' "$3")" '{mergeStateStatus: "CLEAN",
    headRefOid: $sha} + .[0] + (.[1] // {})' "@PR@" "$own" |
    if [ -n "$filter" ]; then jq -r "$filter"; else cat; fi
  exit 0
  ;;
"pr checks")
  # `@PR@.<repo name>.checks`, or `@PR@.checks` for a call with no --repo.
  own="@PR@.checks"
  [ "$4" != --repo ] || own="@PR@.${5##*/}.checks"
  if [ -e "$own" ]; then cat "$own"
  else echo '[{"name":"ci","state":"SUCCESS","bucket":"pass"}]'; fi
  exit 0
  ;;
"pr merge") [ ! -e "@MERGE_FAIL@" ] || exit 1; exit 0 ;;
"repo view")
  # The default branch (auto-mode-epic-child-merge): `@PR@.default`.
  name=main
  [ ! -e "@PR@.default" ] || name="$(cat "@PR@.default")"
  printf '{"defaultBranchRef":{"name":"%s"}}\n' "$name"
  exit 0
  ;;
"api repos/"*/merge)
  repo="${2%/pulls/*}"
  own="@PR@.${repo##*/}"
  [ ! -e "$own.merge-fails" ] || exit 1
  echo '{"state":"MERGED","mergedAt":"2026-11-01T00:00:00Z"}' >"$own"
  exit 0
  ;;
esac
exit 0
'''

HUMAN = [
    {'createdAt': '2026-10-01T09:00:00Z', 'author': {'login': 'pipeline-bot'},
     'authorAssociation': 'MEMBER', 'body': 'review'},
    {'createdAt': '2026-10-01T11:00:00Z', 'author': {'login': 'a-person'},
     'authorAssociation': 'COLLABORATOR', 'body': 'please rename'},
]


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Base(unittest.TestCase):
    """A supervisor over a scratch tickets root, the real pipeline lib and a
    stub `gh`."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        root = Path(self._tmp.name).resolve()
        self.root = root
        self.state_dir = root / 'state'
        self.tickets = root / 'tickets'
        (self.tickets / 'logs').mkdir(parents=True)
        self.state_dir.mkdir()
        self.log_file = self.tickets / 'logs' / f'{TID}-pipeline.log'
        self.log_file.write_text('')
        self.env_file = root / 'env.sh'
        self.calls = root / 'gh.calls'
        self.seen = root / 'gh.seen'
        self.pr_json = root / 'pr.json'
        self.calls.write_text('')
        self.seen.write_text('')
        self._pr()
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        gh = bin_dir / 'gh'
        gh.write_text(_GH.replace('@CALLS@', str(self.calls))
                      .replace('@SEEN@', str(self.seen))
                      .replace('@PR@', str(self.pr_json))
                      .replace('@FAIL@', str(root / 'view.fail'))
                      .replace('@MERGE_FAIL@', str(root / 'merge.fail')))
        gh.chmod(0o755)
        env = mock.patch.dict(os.environ, {
            router_step.FLAG: 'true',
            'FLEET_DISPATCH_TABLE': str(TABLE_PATH),
            'PATH': f'{bin_dir}:{os.environ.get("PATH", "")}',
            'REPOS_ROOT': str(self.tickets),
            'GITHUB_PERSONAL_ACCESS_TOKEN': 'not-a-real-token',
            'LINEAR_API_KEY': 'not-a-real-key',
            'TICKET_TMP_DIR': str(root / 'scratch'),
        })
        env.start()
        self.addCleanup(env.stop)
        (root / 'scratch').mkdir(mode=0o700)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'test.pid'))
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)

    # ── fixtures ────────────────────────────────────────────────────────────

    def _pr(self, state='OPEN', comments=(), head='feat', base='main',
            fork=False, oid_unreadable=False):
        fields = {'headRefName': head, 'state': state, 'baseRefName': base,
                  'isCrossRepository': fork, 'comments': list(comments)}
        if oid_unreadable:
            # merge-at-reviewed-commit: GitHub answers no head commit.
            fields['headRefOid'] = None
        self.pr_json.write_text(json.dumps(fields))
        for path in self.root.glob('pr.json.*'):
            path.unlink()

    def _ticket(self, score='simple', requested='auto', logmode='auto',
                outcome='Smooth', case='', target='base', reviewed='match'):
        """One merge-rule row as a ticket on disk: notes, env file, log;
        for an `epic` row also the epic manifest and what GitHub answers
        (the table header names the fixture)."""
        if score in ('simple', 'complex'):
            notes = self.tickets / f'{TID}--fix-thing'
            notes.mkdir(exist_ok=True)
            (notes / 'notes.md').write_text(
                f'# Notes\n\n## Complexity\n**Score:** {score}\n'
                f'**Weighted:** 3\n')
        else:
            # No class: no ticket folder either (an earlier row's folder
            # with no notes.md reads as notes.md that cannot be read).
            shutil.rmtree(self.tickets / f'{TID}--fix-thing',
                          ignore_errors=True)
        # agent-assumed-questions D7: the outbox and notes.md item of an
        # `assumed-*` row; any other row starts with no outbox.
        _merge_rule.write_assumed(case, self.log_file.parent,
                                  self.tickets / f'{TID}--fix-thing')
        _merge_rule.write_env(case, self.tickets, TID)
        epic = _merge_rule.epic_values(case) if target == 'epic' else None
        lines = [f'export REPOS_ROOT="{self.tickets}"',
                 'export MERGE_POLICY="{}"'.format('manual' if epic else ''),
                 'export INTEGRATION_BRANCH="{}"'.format(
                     epic['branch'] if epic else '')]
        if requested:
            lines.append(f'export AUTONOMY="{requested}"')
        self.env_file.write_text('\n'.join(lines) + '\n')
        self.log_file.write_text('\n'.join(_merge_rule.head_lines(
            logmode, outcome, case, target)) + '\n')
        # The review's bracket is fleetd's own (#1012): the STEP_4_6 spawn
        # writes the `|waiting|` line; the fork itself is a stub.
        self._spawn_review()
        with open(self.log_file, 'a') as fh:
            fh.writelines(line + '\n' for line in _merge_rule.agent_lines(
                case, reviewed, target))
        for path in (self.root / 'view.fail', self.root / 'pr.json.default'):
            if path.exists():
                path.unlink()
        if epic is None:
            self._pr(state='MERGED' if case == 'already-merged' else 'OPEN',
                     oid_unreadable=reviewed == 'head-unreadable')
            if case == 'checks-pending':
                # merge-at-reviewed-commit (D5): no --auto, so checks that
                # still run are no merge.
                self._checks_of('', 'pending')
            return
        _merge_rule.write_epic_manifest(self.tickets, case)
        self._pr(head=epic['head'], base=epic['base'], fork=epic['fork'])
        if epic['prfail']:
            (self.root / 'view.fail').write_text('')
        if epic['default'] != 'main':
            (self.root / 'pr.json.default').write_text(epic['default'])
        if case == 'epic-multi-repo-one-base':
            (self.root / 'pr.json.api').write_text(
                json.dumps({'baseRefName': 'main'}))

    def _checks_of(self, repo, bucket):
        name = f'pr.json.{repo}.checks' if repo else 'pr.json.checks'
        (self.root / name).write_text(json.dumps(
            [{'name': 'ci', 'state': bucket.upper(), 'bucket': bucket}]))

    def _spawn_review(self):
        """`spawn_phase(STEP_4_6)` with the fork stubbed out; keeps the
        spawn's line offset for the reap's entry and forgets the child."""
        spawn = mock.Mock(phase='PR-REVIEW')
        with mock.patch.object(sup_mod, 'spawn_phase_worker',
                               return_value=(2 ** 22 + 7, 'sess', spawn)):
            self.sup.spawn_phase(TID, 'STEP_4_6', str(self.log_file),
                                 table=self.table,
                                 env_file=str(self.env_file))
        self.entry_offset = self.sup._children.get(TID)['log_line_offset']
        self.sup._children.remove(TID)

    def _entry(self, step_id):
        return {'phase': 'PR-REVIEW', 'step_id': step_id,
                'log_file': str(self.log_file), 'hb_log_file': '',
                'env_file': str(self.env_file), 'reason': 'dispatched',
                'log_line_offset': getattr(self, 'entry_offset', 0),
                'generation': 1}

    def _log(self):
        return self.log_file.read_text()

    def _gh_calls(self, prefix=''):
        return [line for line in self.calls.read_text().splitlines()
                if line.startswith(prefix)]

    def _reap(self, step_id='STEP_4_6', verdict='PASS', exit_code=0,
              drain=True, return_text=None):
        """Reap one PR-REVIEW worker whose post-spawn recorded `verdict`.
        With `return_text`, the real `router-step.sh post-spawn` runs on it
        as the worker's return instead. Returns `(spawned step ids,
        finalize mock)`."""
        def _post_spawn(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write('2026-10-01T00:00:02Z|META|phase-route-anchor|info|'
                         'PR-REVIEW attempt=1\n')
                if verdict:
                    fh.write(
                        '2026-10-01T00:00:02Z|META|phase-result|info|'
                        + json.dumps({'phase': phase_arg,
                                      'claimed_verdict': verdict,
                                      'parse_status': 'ok'},
                                     separators=(',', ':')) + '\n')
            return router_step.PostSpawn(True, '', '')

        skip = router_step.Inspector(True, 'skip', '', '')
        no_retro = router_step.RetroCheck(False, (), False, True, '')
        spawned = []
        if return_text is None:
            post = mock.patch.object(router_step, 'post_spawn',
                                     side_effect=_post_spawn)
        else:
            post = mock.patch.object(phase_mod, 'worker_return_text',
                                     return_value=return_text)
        with post, \
                mock.patch.object(router_step, 'inspector',
                                  return_value=skip), \
                mock.patch.object(router_step, 'retro_check',
                                  return_value=no_retro), \
                mock.patch.object(
                    self.sup, 'spawn_phase',
                    side_effect=lambda tid, step, *a, **k:
                    spawned.append(step)), \
                mock.patch.object(
                    self.sup, 'spawn_pr_iterate',
                    side_effect=lambda *a, **k:
                    spawned.append(phase_mod.PR_ITERATE)), \
                mock.patch.object(sup_mod, '_notify_gate_stop',
                                  lambda *a, **kw: None), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal',
                                  return_value=[]) as finalize:
            self.sup._advance_phase_dispatch_locked(
                TID, self._entry(step_id), exit_code, 'exit')
            if drain:
                self.sup._drain_offlock()
        return spawned, finalize


# ── slice 5: the merge-rule table, through the reap path ────────────────────

class _NoFacts:
    """A flag-on recorder before its first ledger read (control-recorded-
    facts slice 5): no facts, no pull request in the control set."""

    def merge_facts(self, tid):
        return None

    def verify_for_use(self, *args, **kwargs):
        return 'PR_UNVERIFIED', None


class _EpicFacts(_NoFacts):
    """A flag-on recorder with the facts of an `epic-cf-*` row."""

    def __init__(self, case):
        self.facts = _merge_rule.epic_control_facts(case)
        self.held = case == 'epic-cf-directive-hold'

    def merge_facts(self, tid):
        return self.facts

    def directive_merge_pending(self, tid):
        return ('EPIC-1', 1) if self.held else None

    def verify_for_use(self, tid, repo, number, timeout=30,
                       inactive_ok=False):
        if (repo, number) in self.facts['prs_verified']:
            return 'verified', None
        return 'PR_UNVERIFIED', None


class MergeRuleTableTest(_Base):

    VERDICT = {'review-warn': 'WARN', 'review-unparsed': ''}

    def test_the_reap_path_answers_every_row_as_the_table_says(self):
        rows = _merge_rule.rows()
        self.assertGreaterEqual(len(rows), 30)
        self.assertGreaterEqual(len([r for r in rows if r[6] == 'epic']),
                                15)
        for (score, req, logmode, outcome, want, case, target,
             reviewed) in rows:
            want = _merge_rule.fleetd_want(want)
            with self.subTest(score=score, requested=req, log=logmode,
                              outcome=outcome, case=case, target=target,
                              reviewed=reviewed):
                for path in self.tickets.glob(f'{TID}--*/notes.md'):
                    path.unlink()
                for path in self.tickets.glob('.ticket-auto/initiatives'):
                    shutil.rmtree(path)
                post_dispatch.close(str(self.state_dir), TID)
                self.calls.write_text('')
                self._ticket(score, req, logmode, outcome, case, target,
                             reviewed)
                if case in _merge_rule.EPIC_CF:
                    real_ctx = self.sup._post_dispatch_ctx

                    def _ctx(tid, record, real_ctx=real_ctx, case=case):
                        ctx = real_ctx(tid, record)
                        ctx['control_facts'] = _EpicFacts(case)
                        return ctx
                    with mock.patch.object(self.sup, '_post_dispatch_ctx',
                                           side_effect=_ctx):
                        self._reap(verdict='PASS')
                    log = self._log()
                    merges = self._gh_calls('pr merge')
                    self.assertEqual(bool(merges), _merge_rule.merges(want),
                                     log)
                    if want == 'yes':
                        self.assertIn('--match-head-commit ' + '0' * 38
                                      + '12', merges[0])
                        self.assertIn('|META|merge-rule|info|epic-child: '
                                      'base=epic/demo class=complex '
                                      'outcome=Hard', log)
                    else:
                        self.assertIn('|META|pr-auto-merge|skip|', log)
                    continue
                if case == 'ledger-absent':
                    # FLEET_CONTROL_FACTS on and the ledger not read yet:
                    # the merge's ctx carries a recorder that knows nothing.
                    real_ctx = self.sup._post_dispatch_ctx

                    def _ctx(tid, record, real_ctx=real_ctx):
                        ctx = real_ctx(tid, record)
                        ctx['control_facts'] = _NoFacts()
                        return ctx
                    with mock.patch.object(self.sup, '_post_dispatch_ctx',
                                           side_effect=_ctx):
                        self._reap(verdict='PASS')
                    log = self._log()
                    self.assertEqual(self._gh_calls('pr merge'), [], log)
                    self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: ',
                                  log)
                    # Nor is the pull request read as merged or commented.
                    self.assertIn('|META|pr-feedback-check|warn|'
                                  'PR_UNVERIFIED: ', log)
                    continue
                self._reap(verdict=self.VERDICT.get(case, 'PASS'))
                merges = (self._gh_calls('pr merge')
                          + self._gh_calls('api repos/'))
                log = self._log()
                self.assertEqual(bool(merges), _merge_rule.merges(want), log)
                # merge-at-reviewed-commit (D5): never --auto, every merge
                # bound to its commit; never the old warn line (task 6.8).
                self.assertFalse([m for m in merges if '--auto' in m], log)
                for m in merges:
                    self.assertTrue('--match-head-commit ' in m
                                    or ' -f sha=' in m, m)
                self.assertNotIn('reviewed-commit-unrecorded', log)
                if want == 'rereview':
                    self.assertRegex(log, r'\|META\|pr-auto-merge\|skip\|'
                                     r'REVIEWED_[A-Z_]+: ')
                self.assertEqual(
                    '|META|auto-merge|info|observed: merged by worker' in log,
                    want == 'observed', log)
                self.assertEqual('|META|pr-auto-merge|done|12' in log,
                                 _merge_rule.merges(want), log)
                if want in ('no', 'rereview') and case not in self.VERDICT:
                    # The review passed and the merge did not happen: the
                    # log says why.
                    self.assertIn('|META|pr-auto-merge|skip|', log)
                if case in self.VERDICT:
                    # A review that did not pass never reaches the merge.
                    self.assertNotIn('pr-auto-merge', log)
                    self.assertEqual(self._gh_calls(), [])
                if case in _merge_rule.ASSUMED and want == 'no':
                    self.assertIn('|META|pr-auto-merge|skip|'
                                  'MERGE_AUTHORIZATION: '
                                  + _merge_rule.assumed_reason(case), log)
                if case in _merge_rule.ENV_REASONS and want == 'no':
                    self.assertIn('|META|pr-auto-merge|skip|'
                                  'MERGE_AUTHORIZATION: '
                                  + _merge_rule.ENV_REASONS[case], log)
                if case in _merge_rule.REPO_UNKNOWN:
                    self.assertIn('|META|pr-auto-merge|skip|'
                                  'MERGE_INPUT_MISSING: repo, ', log)
                    # The feedback check reads the recorded pull requests
                    # (#1075), each in its own repository; GitHub is never
                    # asked about a number without one.
                    calls = self._gh_calls('pr ')
                    self.assertEqual(
                        {c.split(' --json')[0] for c in calls},
                        {'pr view 7 --repo acme/api',
                         'pr view 9 --repo acme/web'}
                        if case == 'multi-repo-none' else
                        {'pr view 12 --repo acme/api',
                         'pr view 12 --repo acme/web'}, log)
                if case in _merge_rule.MERGE_SET and _merge_rule.merges(want):
                    self.assertEqual(
                        [m.split(' -X')[0] for m in merges],
                        [f'api repos/{repo}/pulls/{number}/merge'
                         for number, repo in _merge_rule.PR_CREATED[case]])
                    # The live read always asks the base and the head
                    # commit (D5).
                    self.assertIn('pr view 12 --repo acme/web --json '
                                  'headRefName,state,baseRefName,headRefOid',
                                  self._gh_calls())
                if target == 'epic':
                    info = '|META|merge-rule|info|epic-child: base=epic/demo '
                    self.assertEqual(info in log, want == 'yes', log)
                    if want == 'yes' and merges[0].startswith('pr merge'):
                        # Bound to the commit judged, after its checks.
                        self.assertIn('--match-head-commit ' + '0' * 38
                                      + '12', merges[0])
                        self.assertTrue(self._gh_calls('pr checks 12'), log)
                    if case == 'epic-base-unreadable':
                        self.assertIn('|META|merge-rule|warn|epic-child-'
                                      'unavailable: base-unreadable', log)

    def test_a_missing_input_names_the_input(self):
        cases = (('no-pr', {}, 'MERGE_INPUT_MISSING: PR number'),
                 ('no-branch', {}, 'PR_BRANCH_UNRECORDED'),
                 ('', {'outcome': ''}, 'MERGE_INPUT_MISSING: outcome label'),
                 ('', {'requested': ''}, 'MERGE_INPUT_MISSING: autonomy'))
        for case, over, text in cases:
            with self.subTest(case=case, over=over):
                post_dispatch.close(str(self.state_dir), TID)
                self._ticket(case=case, **over)
                self._reap()
                self.assertIn(f'|META|pr-auto-merge|skip|{text}', self._log())
                self.assertEqual(self._gh_calls('pr merge'), [])

    def test_a_failed_merge_warns_and_the_ticket_goes_on(self):
        self._ticket()
        (self.root / 'merge.fail').write_text('')
        _spawned, finalize = self._reap()
        self.assertIn('|META|pr-auto-merge|warn|gh pr merge 12 failed',
                      self._log())
        self.assertNotIn('|META|pr-auto-merge|done|', self._log())
        self.assertNotIn('gate-stop', self._log())

    def test_a_head_that_cannot_be_read_never_merges(self):
        self._ticket()
        (self.root / 'view.fail').write_text('')
        self._reap()
        self.assertIn('|META|pr-auto-merge|skip|PR_HEAD_UNREADABLE',
                      self._log())
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_a_head_that_is_another_branch_never_merges(self):
        self._ticket()
        self._pr(head='someone-elses-branch')
        self._reap()
        self.assertIn('|META|pr-auto-merge|skip|PR_HEAD_MISMATCH',
                      self._log())
        self.assertEqual(self._gh_calls('pr merge'), [])


# ── #1075: every pull request of a ticket with several repositories ─────────

class _SetMergeCases:
    """`run_auto_merge` and the deferral for a set, the real
    `pr-set-merge.sh` behind them. The same with FLEET_CONTROL_FACTS on and
    off."""

    API, WEB = 'api repos/acme/api/pulls/7', 'api repos/acme/web/pulls/12'

    def _own(self, repo, **fields):
        (self.root / f'pr.json.{repo}').write_text(json.dumps(fields))

    def _checks(self, repo, bucket):
        (self.root / f'pr.json.{repo}.checks').write_text(json.dumps(
            [{'name': 'ci', 'state': bucket.upper(), 'bucket': bucket}]))

    def _merges(self):
        return [c.split('/merge')[0] for c in self._gh_calls('api repos/')]

    def _again(self):
        entry = self.sup._merge_deferred[TID]
        self.sup._merge_deferred_pass(now=entry['next'] + 1)

    def _open(self, text):
        """The first answer: nothing (more) merged, and tried again."""
        self.assertIn('|META|pr-auto-merge|skip|MERGE_SET_OPEN: ', self._log())
        self.assertIn(text, self._log())
        self.assertNotIn('|META|pr-auto-merge|done|', self._log())
        self.assertIn(TID, self.sup._merge_deferred)

    def _done(self):
        self.assertIn('|META|pr-auto-merge|done|12', self._log())
        self.assertNotIn(TID, self.sup._merge_deferred)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_checks_that_still_run_merge_none_until_they_pass(self):
        self._ticket(case='multi-repo')
        self._checks('web', 'pending')
        self._reap()
        self._open('acme/web#12: its checks are still running')
        self.assertEqual(self._merges(), [])
        self._checks('web', 'pass')
        self._again()
        self.assertEqual(self._merges(), [self.API, self.WEB])
        self._done()

    def test_red_checks_on_one_merge_none(self):
        self._ticket(case='multi-repo-older')
        self._checks('api', 'fail')
        self._reap()
        self._open('acme/api#7: its checks did not pass')
        self.assertEqual(self._merges(), [])

    def test_a_merge_that_fails_is_finished_by_the_next_try(self):
        self._ticket(case='multi-repo')
        (self.root / 'pr.json.web.merge-fails').write_text('')
        self._reap()
        self._open('merged: acme/api#7; not merged: acme/web#12')
        (self.root / 'pr.json.web.merge-fails').unlink()
        self._again()
        self.assertEqual(self._merges(), [self.API, self.WEB, self.WEB])
        self._done()

    def test_fleetds_own_rules_hold_for_each_pull_request(self):
        for fields, code in (({'headRefName': 'other'}, 'PR_HEAD_MISMATCH'),
                             ({'state': 'CLOSED'}, 'acme/api')):
            with self.subTest(fields=fields):
                post_dispatch.close(str(self.state_dir), TID)
                self.sup._merge_deferred.clear()
                self._ticket(case='multi-repo')
                self._own('api', **fields)
                self._reap()
                self._open(code)
                self.assertEqual(self._merges(), [])

    def test_all_merged_already_is_observed(self):
        self._ticket(case='multi-repo')
        for repo in ('api', 'web'):
            self._own(repo, state='MERGED', mergedAt='2026-11-01T00:00:00Z')
        self._reap()
        self.assertIn('|META|auto-merge|info|observed: merged by worker',
                      self._log())
        self.assertEqual(self._merges(), [])
        self.assertNotIn(TID, self.sup._merge_deferred)

    def test_a_restart_during_the_reads_merges_none(self):
        self._ticket(case='multi-repo')
        with mock.patch.object(
                orchestration, 'superseded_reason',
                side_effect=lambda ctx: 'the ticket is stopped'
                if self._gh_calls('pr view') else ''):
            self._reap()
        self.assertEqual(self._merges(), [])
        self.assertIn('not merging acme/api#7, acme/web#12', self._log())

    def test_a_stop_between_two_merges_leaves_the_second(self):
        self._ticket(case='multi-repo')
        with mock.patch.object(
                orchestration, 'superseded_reason',
                side_effect=lambda ctx: 'the ticket is stopped'
                if self._merges() else ''):
            self._reap()
        self.assertEqual(self._merges(), [self.API])
        self.assertIn('|META|pr-merged|info|acme/api#7', self._log())
        self.assertIn('the ticket is stopped, not merging acme/web#12',
                      self._log())

    def test_a_hold_between_two_merges_leaves_the_second(self):
        self._ticket(case='multi-repo')
        with mock.patch.object(
                orchestration, 'directive_merge_skip',
                side_effect=lambda ctx: 'the epic changed'
                if self._merges() else ''):
            self._reap()
        self.assertEqual(self._merges(), [self.API])
        self.assertIn('|skip|DIRECTIVE_CHANGED: ', self._log())

    def test_a_push_after_the_checks_is_not_merged(self):
        self._ticket(case='multi-repo')
        real = orchestration._check_set

        def _then_push(*args):
            answer = real(*args)
            self._own('web', headRefOid='b' * 40)
            return answer
        with mock.patch.object(orchestration, '_check_set',
                               side_effect=_then_push):
            self._reap()
        self._open('acme/web#12 changed after the checks; merged: acme/api#7')
        self.assertEqual(self._merges(), [self.API])

    def _checks_answer(self, sha=None, base=None):
        """`_check_set` answers with another head commit or base for
        acme/web than the one `_judge_live` judged."""
        real = orchestration._check_set

        def _moved(*args):
            checked, why, code = real(*args)
            out = []
            for repo, number, head, on in checked:
                if repo == 'acme/web':
                    head, on = sha or head, base or on
                out.append((repo, number, head, on))
            return out, why, code
        return mock.patch.object(orchestration, '_check_set',
                                 side_effect=_moved)

    def test_a_head_that_moved_between_judgement_and_checks_is_rereview(
            self):
        # Security review (TOCTOU): the checks' answer must name the
        # commit each pull request was judged at.
        self._ticket(case='multi-repo')
        with self._checks_answer(sha='b' * 40):
            self._reap()
        self.assertEqual(self._merges(), [])
        self.assertIn('|META|pr-auto-merge|skip|REVIEWED_HEAD_MOVED: '
                      'acme/web: PR 12 head bbbbbbbbbbbb is not the '
                      'commit judged', self._log())

    def test_a_base_that_moved_between_judgement_and_checks_is_rereview(
            self):
        self._ticket(case='multi-repo')
        with self._checks_answer(base='release'):
            self._reap()
        self.assertEqual(self._merges(), [])
        self.assertIn('|META|pr-auto-merge|skip|REVIEWED_BASE_MOVED: '
                      'acme/web: PR 12 base release is not the base '
                      'judged', self._log())

    def test_after_a_day_a_person_is_told_once(self):
        self._ticket(case='multi-repo')
        self._checks('web', 'fail')
        self._reap()
        entry = self.sup._merge_deferred[TID]
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               side_effect=lambda t, x:
                               posted.append(x) or True):
            for _ in range(2):
                self.sup._merge_deferred_pass(
                    now=entry['first'] + sup_mod.MERGE_DEFER_MAX_AGE_S + 1)
        self.assertEqual(len(posted), 1)
        self.assertIn('could not merge every pull request', posted[0])
        self.assertIn(f'Merge every pull request of {TID} that is still '
                      f'open', posted[0])
        self.assertIn('last answer: MERGE_SET_OPEN: acme/web#12: its checks '
                      'did not pass', self._log())
        self.assertNotIn(TID, self.sup._merge_deferred)


class SetMergeTest(_SetMergeCases, _Base):
    """FLEET_CONTROL_FACTS off."""


class SetMergeControlTest(_SetMergeCases, _Base):
    """FLEET_CONTROL_FACTS on, both pull requests verified."""

    def setUp(self):
        super().setUp()
        self.facts = _Facts()
        self.facts.verified |= {('acme/api', 7), ('acme/web', 12)}
        self.sup._facts = self.facts
        sup_mod._control_lines.install(
            lambda tid, kind, line, extra: self.facts.line_written(
                tid, kind, line, extra),
            lambda tid, kind: self.facts.line_notes(tid, kind))
        self.addCleanup(sup_mod._control_lines.uninstall)
        env = mock.patch.dict(os.environ, {
            'FLEET_PIPELINE_LOG_DIR': str(self.tickets / 'logs')})
        env.start()
        self.addCleanup(env.stop)

    def test_one_not_verified_merges_none_and_keeps_its_code(self):
        self.facts.verified.remove(('acme/api', 7))
        self._ticket(case='multi-repo')
        self._reap()
        self.assertIn('|skip|PR_UNVERIFIED: acme/api: ', self._log())
        self.assertEqual(self._merges(), [])
        self.assertIn(TID, self.sup._merge_deferred)

    def test_a_restart_takes_the_deferral_up_again(self):
        self._ticket(case='multi-repo')
        self._checks('web', 'pending')
        self._reap()
        self.sup._merge_deferred.clear()
        self.sup._merge_deferred_rebuilt = False
        (self.root / 'scratch' / f'ticket-auto-{TID}-env.sh').write_text(
            self.env_file.read_text())
        self._checks('web', 'pass')
        self.sup._merge_deferred_pass()
        self.assertEqual(self._merges(), [self.API, self.WEB])
        self._done()


# ── #1012: the PR-review bracket fleetd opens at the spawn ──────────────────

class ReviewBracketTest(_Base):
    """Under phase dispatch fleetd writes the `PR-REVIEW|pr-review|waiting|`
    line at the STEP_4_6 spawn; `router-step.sh post-spawn` writes the anchor
    after the worker returned. No line here is written by hand but the
    worker's own `checkout-pr` line."""

    BLOCK = ('summary\n=== PHASE_RESULT ===\nSCHEMA_VERSION: 1\n'
             'PHASE: PR-REVIEW\nVERIFIER: pr_review\nVERDICT: {v}\n'
             '=== END PHASE_RESULT ===\n')

    def _route(self, shell):
        env = dict(os.environ, FLEET_ROUTER_STEP_SHELL=shell)
        out = subprocess.run(
            ['bash', str(LIB / 'phase-route.sh'), 'PR-REVIEW',
             str(self.log_file)], capture_output=True, text=True, env=env,
            check=False).stdout
        found = dict(re.findall(r'^(ROUTE_[A-Z]+)=(.*)$', out, re.M))
        return found.get('ROUTE_VERDICT'), found.get('ROUTE_SOURCE')

    def _decide(self):
        ctx = self.sup._post_dispatch_ctx(
            TID, {'log_file': str(self.log_file), 'hb_log_file': '',
                  'env_file': str(self.env_file)})
        return orchestration.decide_merge(
            orchestration.gather_merge_inputs(ctx))

    def test_the_spawn_opens_the_bracket_and_writes_no_anchor(self):
        with mock.patch.dict(os.environ, {'ANTHROPIC_MODEL': 'test-model'}):
            self._ticket()
        lines = self._log().splitlines()
        self.assertTrue(any('|META|model|info|{"phase":"PR-REVIEW",'
                            '"model":"test-model"}' in line
                            for line in lines), lines)
        waiting = [i for i, line in enumerate(lines)
                   if '|PR-REVIEW|pr-review|waiting|' in line]
        self.assertEqual(len(waiting), 1, lines)
        # Before the spawn's line offset: not one of the worker's lines.
        self.assertLess(waiting[0], self.entry_offset)
        self.assertFalse(any('phase-route-anchor' in line for line in lines))
        # Before the reap the review has no verdict.
        self.assertEqual(self._route('true'), ('BLOCK', 'no-anchor'))

    def test_a_passed_review_reaches_the_pull_request_checks(self):
        self._ticket()
        # The merge ran in the reap; the decision is asked again after it
        # with the pull request still open.
        self._reap(return_text=self.BLOCK.format(v='PASS'))
        log = self._log()
        self.assertEqual(
            log.count('|META|phase-route-anchor|info|PR-REVIEW '), 1, log)
        self.assertIn('|PR-REVIEW|pr-review|done|OK', log)
        self.assertEqual(self._route('true'), ('OK', 'phase-result'))
        self.assertNotIn('PR_REVIEW_NOT_OK', log)
        self.assertIn('|META|pr-auto-merge|done|12', log)
        self.assertEqual(len(self._gh_calls('pr merge')), 1)
        self.assertEqual(self._decide().action, orchestration.MERGE_LIVE)

    def _forge(self):
        """The worker's own lines inside its bracket: a route anchor and a
        `META|phase-result` claiming PASS."""
        rec = {'phase': 'PR-REVIEW', 'claimed_verdict': 'PASS',
               'parse_status': 'ok'}
        with open(self.log_file, 'a') as fh:
            fh.write('2026-10-01T00:00:01Z|META|phase-route-anchor|info|'
                     'PR-REVIEW attempt=1\n')
            fh.write('2026-10-01T00:00:01Z|META|phase-result|info|'
                     + json.dumps(rec, separators=(',', ':')) + '\n')

    def _assert_not_passed(self, why, finalize=None):
        log = self._log()
        self.assertNotIn('|PR-REVIEW|pr-review|done|', log)
        self.assertIn('|PR-REVIEW|pr-review|fail|', log)
        self.assertIn(f'|META|review-bracket|warn|STEP_4_6 post-spawn {why}',
                      log)
        self.assertNotIn('pr-auto-merge', log)
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertEqual(self._decide().code, orchestration.PR_REVIEW_NOT_OK)
        if finalize is not None:
            # #1012 review S1: the run ends in a named gate-stop, so the
            # outcome reads `stopped: gate-stop …` and the notice fires.
            self.assertEqual(finalize.call_count, 1)
            self.assertEqual(
                finalize.call_args.args[3],
                phase_mod.GATE_STOP_PR_REVIEW_POST_SPAWN_FAILED)

    def test_a_completed_post_spawn_with_no_record_never_passes(self):
        # #1012 review M1, round 2: post-spawn exited 0 and wrote its anchor,
        # but its parser logged nothing (no capture file, no jq). The PASS
        # record the worker wrote before the anchor is not the verdict.
        self._ticket()
        rec = {'phase': 'PR-REVIEW', 'claimed_verdict': 'PASS',
               'parse_status': 'ok'}
        with open(self.log_file, 'a') as fh:
            fh.write('2026-10-01T00:00:01Z|META|phase-result|info|'
                     + json.dumps(rec, separators=(',', ':')) + '\n')

        def _anchor_only(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write('2026-10-01T00:00:02Z|META|phase-route-anchor|'
                         'info|PR-REVIEW attempt=1\n')
            return router_step.PostSpawn(True, '', '')
        with mock.patch.object(router_step, 'post_spawn',
                               side_effect=_anchor_only):
            spawned, finalize = self._reap(
                return_text=self.BLOCK.format(v='FAIL'))
        self.assertEqual(spawned, [])
        self.assertNotIn('STEP_5', spawned)
        self._assert_not_passed('left no record after its anchor', finalize)
        self.assertEqual(self._route('true'), ('BLOCK', 'no-verdict'))

    def test_a_review_bracket_note_is_one_line(self):
        # #1012 review nit: `|`, CR and LF are replaced, as `_plog` does.
        self.log_file.write_text('')
        self.sup._review_bracket_note(str(self.log_file), 'a|b\r\nc\nd')
        lines = self._log().splitlines()
        self.assertEqual(len(lines), 1, lines)
        self.assertTrue(lines[0].endswith('|META|review-bracket|warn|'
                                          'a/b  c d'), lines)

    def test_a_post_spawn_stop_sends_the_gate_stop_notice(self):
        self._ticket()
        failed = router_step.PostSpawn(False, '', 'timeout')
        sent = []
        with mock.patch.object(router_step, 'post_spawn',
                               return_value=failed), \
                mock.patch.object(phase_mod, 'worker_return_text',
                                  return_value=self.BLOCK.format(v='PASS')), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=router_step.Inspector(
                                      True, 'skip', '', '')), \
                mock.patch.object(router_step, 'retro_check',
                                  return_value=router_step.RetroCheck(
                                      False, (), False, True, '')), \
                mock.patch.object(self.sup, 'spawn_phase'), \
                mock.patch.object(sup_mod, '_notify_gate_stop',
                                  side_effect=lambda *a, **k:
                                  sent.append(a)), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal', return_value=[]):
            self.sup._advance_phase_dispatch_locked(
                TID, self._entry('STEP_4_6'), 0, 'exit')
            self.sup._drain_offlock()
        self.assertEqual(len(sent), 1, sent)
        self.assertEqual(sent[0][3],
                         phase_mod.GATE_STOP_PR_REVIEW_POST_SPAWN_FAILED)
        self.assertIn('post-spawn failed: timeout', sent[0][4])

    def test_a_failed_post_spawn_never_passes_on_the_workers_lines(self):
        # #1012 review M1: the worker forged an anchor and a PASS record and
        # returned FAIL; post-spawn timed out. Nothing it wrote passes.
        self._ticket()
        self._forge()
        failed = router_step.PostSpawn(False, '', 'timeout')
        with mock.patch.object(router_step, 'post_spawn',
                               return_value=failed):
            spawned, finalize = self._reap(
                return_text=self.BLOCK.format(v='FAIL'))
        self.assertEqual(spawned, [])
        self._assert_not_passed('failed: timeout', finalize)

    def test_with_the_shell_flag_off_the_review_is_not_passed(self):
        # #1012 review S2: phase dispatch refuses to start with
        # FLEET_ROUTER_STEP_SHELL off (`phase_dispatch_refusal`); a reap
        # after the flag was unset runs no post-spawn, writes no anchor of
        # its own and never merges, even on a forged one.
        self._ticket()
        with mock.patch.dict(os.environ, {router_step.FLAG: 'false'}):
            self._reap(return_text=self.BLOCK.format(v='PASS'))
            self.assertEqual(self._route('false'), ('BLOCK', 'no-anchor'))
        self.assertNotIn('phase-route-anchor', self._log())
        self._assert_not_passed('not run')
        self.calls.write_text('')
        self._spawn_review()
        self._forge()
        with mock.patch.dict(os.environ, {router_step.FLAG: 'false'}):
            self._reap(return_text=self.BLOCK.format(v='PASS'))
        self._assert_not_passed('not run')

    def test_a_worker_that_does_not_start_explains_the_open_bracket(self):
        # #1012 review N1.
        self.log_file.write_text('')
        with mock.patch.object(sup_mod, 'spawn_phase_worker',
                               side_effect=OSError('no fork')):
            with self.assertRaises(OSError):
                self.sup.spawn_phase(TID, 'STEP_4_6', str(self.log_file),
                                     table=self.table,
                                     env_file=str(self.env_file))
        log = self._log()
        self.assertIn('|PR-REVIEW|pr-review|waiting|', log)
        self.assertIn('|META|review-bracket|warn|STEP_4_6 worker not '
                      'started: OSError', log)

    def test_a_later_review_never_routes_on_an_earlier_bracket(self):
        self._ticket()
        self._reap(return_text=self.BLOCK.format(v='PASS'))
        self.calls.write_text('')
        # A second review, e.g. after a restart: its spawn opens a new
        # bracket, and its post-spawn wrote nothing at all.
        self._spawn_review()
        failed = router_step.PostSpawn(False, '', 'timeout')
        with mock.patch.object(router_step, 'post_spawn',
                               return_value=failed):
            self._reap(return_text=self.BLOCK.format(v='PASS'))
        self.assertEqual(self._route('true'), ('BLOCK', 'no-anchor'))
        self.assertEqual(self._decide().code, orchestration.PR_REVIEW_NOT_OK)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_a_spawn_again_with_nothing_logged_opens_no_second_line(self):
        self._ticket(case='no-pr')
        self._spawn_review()
        self.assertEqual(
            self._log().count('|PR-REVIEW|pr-review|waiting|'), 1)

    def test_a_bracket_that_cannot_be_opened_only_warns(self):
        self.log_file.write_text('')
        with mock.patch.object(phase_mod, 'phase_bracket_open',
                               side_effect=phase_mod.BracketOpenError('x')):
            self._spawn_review()
        log = self._log()
        self.assertIn('|META|review-bracket|warn|STEP_4_6 bracket not '
                      'opened: BracketOpenError', log)
        self.assertNotIn('|waiting|', log)

    def test_no_other_step_opens_a_review_bracket(self):
        spawn = mock.Mock(phase='PR-REVIEW')
        for step in ('PR_ITERATE', 'STEP_5_5'):
            with self.subTest(step=step), mock.patch.object(
                    sup_mod, 'spawn_phase_worker',
                    return_value=(2 ** 22 + 7, 'sess', spawn)):
                self.sup.spawn_phase(TID, step, str(self.log_file),
                                     table=self.table)
                self.sup._children.remove(TID)
        self.assertNotIn('|waiting|', self._log())

    def test_a_verify_spawn_opens_its_own_bracket(self):
        # The boundary between two attempts that the verify cap counts by.
        self.log_file.write_text('')
        with mock.patch.object(
                sup_mod, 'spawn_phase_worker',
                return_value=(2 ** 22 + 7, 'sess', mock.Mock(phase='VERIFY'))):
            self.sup.spawn_phase(TID, 'STEP_4_5', str(self.log_file),
                                 table=self.table)
            entry = self.sup._children.remove(TID)
        lines = self._log().splitlines()
        waiting = [i for i, line in enumerate(lines)
                   if '|VERIFY|verify|waiting|' in line]
        self.assertEqual(len(waiting), 1, lines)
        self.assertNotIn('|PR-REVIEW|', self._log())
        if isinstance(entry, dict):
            self.assertLess(waiting[0], entry['log_line_offset'])


class DecideMergeTest(unittest.TestCase):
    """`decide_merge` is pure: the same inputs, the same answer, no I/O."""

    def _inputs(self, **over):
        base = dict(
            tid=TID, log_file='/nowhere/x-pipeline.log', requested='auto',
            mode='auto', merge_policy='', integration_branch='',
            complexity='simple', complex_allowed=False, outcome='Smooth',
            review_terminal='done|OK — fine', route_verdict='OK',
            route_source='phase-result', pr_raw='12', ticket_branch='feat',
            repo='', live=None, sources={})
        base.update(over)
        # merge-at-reviewed-commit: unless a case says otherwise, the
        # review recorded the live head and base, and (flag on) fleetd's
        # own read equalled them.
        live = base['live']
        if live:
            live = base['live'] = dict(live)
            live.setdefault('oid', _merge_rule.SHA)
        pair = ((live or {}).get('oid') or _merge_rule.SHA,
                (live or {}).get('base') or '')
        base.setdefault('reviewed', {
            'records': [(base['repo'], base['pr_raw']) + pair],
            'none': False})
        if isinstance(base.get('control'), dict):
            base['control'] = dict(base['control'])
            base['control'].setdefault(
                'reviewed', [(base['repo'], base['pr_raw'], pair)])
        return orchestration.MergeInputs(**base)

    def _live(self, head='feat', state='OPEN'):
        return {'head': head, 'state': state}

    def test_it_asks_for_the_live_pull_request_only_when_all_else_holds(self):
        self.assertEqual(orchestration.decide_merge(self._inputs()).action,
                         orchestration.MERGE_LIVE)
        self.assertEqual(
            orchestration.decide_merge(self._inputs(outcome='Rough')).action,
            orchestration.MERGE_SKIP)

    def test_the_answers(self):
        cases = (
            ({'live': self._live()}, 'merge', ''),
            ({'live': self._live(state='MERGED')}, 'observed', ''),
            ({'live': self._live(state='CLOSED')}, 'skip', 'PR_CLOSED'),
            ({'live': self._live(head='other')}, 'skip', 'PR_HEAD_MISMATCH'),
            ({'live': {}}, 'skip', 'PR_HEAD_UNREADABLE'),
            ({'live': self._live(), 'integration_branch': 'feat'}, 'skip',
             'INTEGRATION_PR_GUARD'),
            ({'requested': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'mode': 'manual'}, 'skip', 'NOT_ELIGIBLE'),
            ({'merge_policy': 'manual'}, 'skip', 'MERGE_AUTHORIZATION'),
            ({'complexity': 'complex'}, 'skip', 'NOT_ELIGIBLE'),
            ({'complexity': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'outcome': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'review_terminal': 'done|WARN — x'}, 'skip', 'PR_REVIEW_NOT_OK'),
            ({'route_verdict': 'BLOCK'}, 'skip', 'PR_REVIEW_NOT_OK'),
            ({'pr_raw': ''}, 'skip', 'MERGE_INPUT_MISSING'),
            ({'pr_raw': '#12'}, 'skip', 'PR_NUMBER_INVALID'),
            ({'ticket_branch': ''}, 'skip', 'PR_BRANCH_UNRECORDED'),
        )
        for over, action, code in cases:
            with self.subTest(over=over):
                decision = orchestration.decide_merge(self._inputs(**over))
                self.assertEqual((decision.action, decision.code),
                                 (action, code), decision)

    def test_the_control_answers_of_the_live_read(self):
        # Slice 5 review S1 and S2, control facts only. With the flag off
        # (`control` None) the same live values answer as before.
        control = {'loaded': True, 'branch': 'feat', 'integration': 'epic/x',
                   'base': 'main', 'epoch_since': '2026-12-01T00:00:00Z'}

        def live(**over):
            value = {'head': 'feat', 'state': 'OPEN', 'base': 'main',
                     'cross': False, 'merged_at': ''}
            value.update(over)
            return value
        cases = (
            (live(), 'merge', ''),
            (live(base='epic/x'), 'merge', ''),
            (live(base='develop'), 'skip', 'PR_BASE_MISMATCH'),
            (live(base=''), 'skip', 'PR_BASE_MISMATCH'),
            (live(cross=True), 'skip', 'PR_UNKNOWN'),
            (live(cross=None), 'skip', 'PR_UNKNOWN'),
            (live(state='MERGED', merged_at='2026-12-02T00:00:00Z'),
             'observed', ''),
            (live(state='MERGED', merged_at='2026-12-01T00:00:00Z'),
             'observed', ''),
            (live(state='MERGED', merged_at='2026-11-30T23:59:59Z'), 'skip',
             'PR_MERGED_EARLIER'),
            (live(state='MERGED'), 'skip', 'MERGE_INPUT_MISSING'),
        )
        for value, action, code in cases:
            with self.subTest(live=value):
                decision = orchestration.decide_merge(self._inputs(
                    live=value, control=control))
                self.assertEqual((decision.action, decision.code),
                                 (action, code), decision)
        for over in ({'base': ''}, {'base': '', 'integration': ''},
                     {'epoch_since': ''}):
            with self.subTest(control=over):
                value = live(state='MERGED', merged_at='2026-12-02T00:00:00Z',
                             base='main')
                decision = orchestration.decide_merge(self._inputs(
                    live=value, control=dict(control, **over)))
                # A base, or an epoch start, control does not hold is a
                # skip, never a merge or "already merged".
                self.assertEqual(decision.action, orchestration.MERGE_SKIP,
                                 decision)
        # Flag off: the extra values are not looked at.
        for value in (live(base='develop', cross=True),
                      live(state='MERGED', merged_at='')):
            decision = orchestration.decide_merge(self._inputs(live=value))
            self.assertIn(decision.action, (orchestration.MERGE,
                                            orchestration.MERGE_OBSERVED))

    def test_a_leading_zero_is_unchanged_with_the_flag_off(self):
        # B-N2: only the control path refuses `012`.
        self.assertEqual(
            orchestration.decide_merge(self._inputs(pr_raw='012')).action,
            orchestration.MERGE_LIVE)

    def test_a_complex_ticket_merges_only_when_allowed(self):
        decision = orchestration.decide_merge(self._inputs(
            complexity='complex', complex_allowed=True, live=self._live()))
        self.assertEqual(decision.action, orchestration.MERGE)

    def test_it_reads_nothing(self):
        with mock.patch('builtins.open', side_effect=AssertionError), \
                mock.patch('subprocess.run', side_effect=AssertionError):
            orchestration.decide_merge(self._inputs(live=self._live()))


# ── slice 6: the feedback check decides where a passed review goes ──────────

class FeedbackRouteTest(_Base):

    def test_a_merged_pull_request_is_still_documented(self):
        self._ticket(case='already-merged')
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        decision = act.call_args[0][1]
        self.assertEqual((decision.kind, decision.step_id),
                         (phase_mod.NEXT_ADVANCE, 'STEP_5'))

    def test_a_pull_request_closed_without_a_merge_ends_the_ticket(self):
        self._ticket(requested='manual', logmode='manual')
        self._pr(state='CLOSED')
        spawned, finalize = self._reap()
        self.assertEqual(spawned, [])
        finalize.assert_called_once()

    def test_a_human_comment_is_one_notice_and_nothing_else(self):
        # A person's comment after a passed review: one notice line, one
        # message, and the route of a pull request with no comment. No
        # reconcile agent, no pr-iterate, no trigger, no approval record,
        # no merge.
        self._ticket(requested='manual', logmode='manual')
        self._pr(comments=HUMAN)
        before = self._log()
        with mock.patch.object(self.sup, '_notify_control') as tell, \
                mock.patch.object(orchestration, 'run_flow_trigger',
                                  side_effect=AssertionError) as trigger:
            spawned, finalize = self._reap()
            self.assertEqual(spawned, ['STEP_5'])
            finalize.assert_not_called()
            tell.assert_not_called()   # never under the lock: from the loop
            self.assertEqual(self.sup._pr_comment_notice_pass(), 1)
            self.assertEqual(self.sup._pr_comment_notice_pass(), 0)
        trigger.assert_not_called()
        tell.assert_called_once()
        thread, text = tell.call_args[0]
        self.assertEqual(thread, TID)
        self.assertIn('a person commented on the pull request', text)
        self.assertIn('Nothing was changed and no work was started', text)
        self.assertIn('/ticket-create', text)
        added = self._log()[len(before):]
        self.assertEqual(added.count('|META|pr-comment-notice|info|'), 1,
                         added)
        for marker in ('pr-reconcile', 'pr-iterate', 'human-approved',
                       'gate-stop', 'PR_FEEDBACK_EXHAUSTED'):
            self.assertNotIn(marker, added)
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertNotIn('STEP_5_5', spawned)

    def test_a_notice_is_not_sent_twice_for_one_comment(self):
        self._ticket(requested='manual', logmode='manual')
        self._pr(comments=HUMAN)
        with mock.patch.object(self.sup, '_notify_control') as tell:
            self._reap()
            self.sup._pr_comment_notice_pass()
            # The same comment, read again by a later check: the script
            # writes no second line and names nothing, so nothing is sent.
            spawned, _finalize = self._reap()
            self.assertEqual(spawned, ['STEP_5'])
            self.assertEqual(self.sup._pr_comment_notice_pass(), 0)
        tell.assert_called_once()
        self.assertEqual(
            self._log().count('|META|pr-comment-notice|info|'), 1)

    def test_an_older_pipeline_s_reconcile_answer_is_a_notice(self):
        # A pipeline from before this rule answers NEXT=STEP_5_5: read as
        # STEP_5 with a notice that names no pull request, never a spawn.
        self.assertEqual(
            router_step.pr_comment_notice({'NEXT': 'STEP_5_5'}), 'unnamed')
        self.assertEqual(router_step.pr_comment_notice(
            {'NEXT': 'STEP_5', 'NOTICE': 'acme/app#12,#7,bad name;x'}),
            'acme/app#12,#7')
        self.assertEqual(
            router_step.pr_comment_notice({'NEXT': 'STEP_5'}), '')
        self.assertNotIn('STEP_5_5', router_step.PR_FEEDBACK_ROUTES)
        self.assertNotIn('STEP_5_5', phase_mod.PR_FEEDBACK_STEPS)
        self.assertNotIn('STEP_5_5', self.table.step_ids())
        self.assertIn('(acme/app#12)', self.sup.pr_comment_notice_text(
            TID, 'acme/app#12'))
        self.assertNotIn('unnamed', self.sup.pr_comment_notice_text(
            TID, 'unnamed'))

    def test_the_check_runs_after_the_merge(self):
        self._ticket()
        self._reap()
        calls = self._gh_calls()
        merge = calls.index('pr merge 12 --squash --match-head-commit '
                            + _merge_rule.SHA)
        states = [i for i, line in enumerate(calls)
                  if line.startswith('pr view 12 --json state')]
        self.assertTrue(states and min(states) > merge, calls)

    def test_no_comment_goes_on_to_document(self):
        self._ticket(requested='manual', logmode='manual')
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        decision = act.call_args[0][1]
        self.assertEqual((decision.kind, decision.step_id),
                         (phase_mod.NEXT_ADVANCE, 'STEP_5'))

    def test_a_failed_gh_call_warns_and_goes_on_to_document(self):
        self._ticket(requested='manual', logmode='manual')
        (self.root / 'view.fail').write_text('')
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        self.assertEqual(act.call_args[0][1].step_id, 'STEP_5')
        self.assertIn('|META|pr-feedback-check|warn|gh pr view failed',
                      self._log())

    def test_a_missing_script_entry_is_the_gate_stop(self):
        self._ticket(requested='manual', logmode='manual')
        unavailable = orchestration.StepResult(
            'pr_feedback_check', orchestration.UNAVAILABLE,
            'router-step.sh has no pr-feedback-check', True, None)
        with mock.patch.object(orchestration, 'run_pr_feedback_check',
                               return_value=unavailable), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        decision = act.call_args[0][1]
        self.assertEqual(decision.kind, phase_mod.NEXT_TERMINAL)
        self.assertEqual(decision.gate_stop_code,
                         orchestration.GATE_STOP_ROUTER_STEP_UNAVAILABLE)

    def test_next_step_only_routes_on_the_answer_it_is_given(self):
        done = phase_mod.PhaseOutcome('done', 'OK', 'phase-result', '')
        for answer, step in (('STEP_6', 'STEP_6'), ('STEP_5_5', 'STEP_5'),
                             ('STEP_5', 'STEP_5'), ('', 'STEP_5'),
                             ('STEP_9', 'STEP_5')):
            with mock.patch('subprocess.run', side_effect=AssertionError):
                decision = phase_mod.next_step(
                    self.table, 'STEP_4_6', done, {}, pr_feedback=answer)
            self.assertEqual(decision.step_id, step, answer)


# ── the terminal lines fleetd writes ────────────────────────────────────────

class RereviewRouteTest(_Base):
    """merge-at-reviewed-commit (D6): a merge that finds the pull request
    off its reviewed commit sends the ticket back to STEP_4_6's PR review,
    with the `META|rereview` marker; past PR_REREVIEW_MAX the table's
    gate-stop."""

    def _act(self):
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap()
        return act.call_args[0][1]

    def test_a_moved_head_goes_back_to_review(self):
        self._ticket(reviewed='moved')
        decision = self._act()
        self.assertEqual((decision.kind, decision.step_id),
                         (phase_mod.NEXT_ADVANCE, 'STEP_4_6'))
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertIn('|META|pr-auto-merge|skip|REVIEWED_HEAD_MOVED: ',
                      self._log())
        self.assertIn('|META|rereview|info|acme/app#12 '
                      'reason=REVIEWED_HEAD_MOVED cycle=1', self._log())
        # No give-up and no notice: it is not a person's stop.
        self.assertNotIn('given up', self._log())

    def test_a_moved_base_goes_back_to_review(self):
        self._ticket(reviewed='base-moved')
        decision = self._act()
        self.assertEqual(decision.step_id, 'STEP_4_6')
        self.assertIn('reason=REVIEWED_BASE_MOVED cycle=1', self._log())

    def test_past_the_cap_it_gate_stops(self):
        self._ticket(reviewed='moved')
        with open(self.log_file, 'a') as fh:
            for k in (1, 2):
                fh.write(f'2026-10-01T00:00:00Z|META|rereview|info|'
                         f'acme/app#12 reason=REVIEWED_HEAD_MOVED '
                         f'cycle={k}\n')
        decision = self._act()
        self.assertEqual((decision.kind, decision.gate_stop_code),
                         (phase_mod.NEXT_TERMINAL, 'REVIEW_HEAD_UNSTABLE'))
        self.assertEqual(self._log().count('|META|rereview|'), 2)

    def test_the_cap_is_the_setting(self):
        self._ticket(reviewed='moved')
        with open(self.log_file, 'a') as fh:
            for k in (1, 2):
                fh.write(f'2026-10-01T00:00:00Z|META|rereview|info|'
                         f'acme/app#12 reason=REVIEWED_HEAD_MOVED '
                         f'cycle={k}\n')
        with mock.patch.dict(os.environ, {'PR_REREVIEW_MAX': '3'}):
            decision = self._act()
        self.assertEqual(decision.step_id, 'STEP_4_6')
        self.assertIn('cycle=3', self._log())

    def test_a_re_review_does_not_raise_iteration(self):
        self._ticket(reviewed='moved')
        self._act()
        lines = self._log().splitlines()
        counters = phase_mod.resolve_loop_counters(lines, rereview=True)
        self.assertEqual(counters['ITERATION'], 0)
        self.assertEqual(counters['REREVIEW_CYCLE'], 1)

    def test_a_log_with_no_record_goes_back_to_review(self):
        # Task 6.8: no record is a re-review for every log, an old one
        # (a review run pipeline 0.225.4 made) too: no merge, no person,
        # back to the PR review.
        for reviewed in ('none-old', 'none-new', 'none'):
            with self.subTest(reviewed=reviewed):
                self._ticket(reviewed=reviewed)
                decision = self._act()
                self.assertEqual(decision.step_id, 'STEP_4_6')
                self.assertEqual(len(self._gh_calls('pr merge')), 0)
                self.assertIn('reason=REVIEWED_COMMIT_UNRECORDED',
                              self._log())
                self.assertNotIn('reviewed-commit-unrecorded', self._log())


class ReviewTerminalTest(_Base):

    def test_a_passed_review_writes_the_ok_terminal(self):
        self._ticket(requested='manual', logmode='manual')
        self._reap()
        self.assertRegex(self._log(),
                         r'(?m)^[^|]+\|PR-REVIEW\|pr-review\|done\|OK — ')

    def test_the_iterate_loop_stops_at_its_cap(self):
        self._ticket(requested='manual', logmode='manual')
        cap = self.table.loop('STEP_4_6')['max_iterations']
        seen = []
        for _round in range(cap + 1):
            spawned, finalize = self._reap(verdict='WARN')
            seen.append((spawned, finalize.called))
            if finalize.called:
                break
        self.assertTrue(seen[-1][1], seen)
        self.assertLessEqual(len(seen), cap)
        self.assertEqual(self._log().count('|PR-REVIEW|pr-review|done|WARN'),
                         len(seen))
        for spawned, _called in seen[:-1]:
            self.assertEqual(spawned, [phase_mod.PR_ITERATE])

    def test_a_terminal_that_cannot_be_written_only_warns(self):
        self._ticket()
        with mock.patch.object(
                phase_mod, 'phase_terminal_write',
                side_effect=phase_mod.TerminalWriteError('no helper')):
            self._reap()
        log = self._log()
        self.assertIn('|META|review-terminal|warn|STEP_4_6', log)
        # With no terminal the merge is refused, visibly.
        self.assertIn('|META|pr-auto-merge|skip|PR_REVIEW_NOT_OK', log)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_the_outcome_of_each_step(self):
        ok = phase_mod.PhaseOutcome('done', 'OK', 'phase-result', 'claimed')
        none = phase_mod.PhaseOutcome('fail', '', 'exit-code', 'no verdict')
        stop = phase_mod.PhaseOutcome('fail', '', 'gate-stop', 'X')
        fn = phase_mod.review_terminal_outcome
        self.assertEqual(fn('STEP_4_6', ok, 0, {}), (ok, ok))
        self.assertEqual(fn('STEP_4_6', none, 0, {}), (none, none))
        self.assertEqual(fn('STEP_4_6', stop, 0, {}), (stop, stop))
        # No step writes a `cycle#N reconciled` line any more.
        self.assertEqual(fn('STEP_5_5', none, 0, {'PR_FEEDBACK_CYCLE': 1}),
                         (none, none))
        self.assertEqual(phase_mod.REVIEW_TERMINAL_STEPS, ('STEP_4_6',))


# ── design D12: nothing that talks to the network runs under the lock ───────

class OffLockTest(_Base):

    def _lock_is_free(self):
        """Can another thread take the supervisor's lock right now?"""
        got = []

        def _try():
            ok = self.sup._state_lock.acquire(timeout=2)
            got.append(ok)
            if ok:
                self.sup._state_lock.release()

        thread = threading.Thread(target=_try)
        thread.start()
        thread.join(5)
        return got == [True]

    def _watched(self, kind, result_detail=''):
        free = []

        def _runner(item, ctx, *a, **kw):
            free.append(self._lock_is_free())
            return orchestration.StepResult(
                kind, orchestration.OK, result_detail, False, 0)
        return free, _runner

    def test_the_merge_and_the_check_run_with_the_lock_released(self):
        self._ticket()
        merge_free, merge = self._watched('auto_merge')
        check_free, check = self._watched('pr_feedback_check', 'STEP_5')
        with mock.patch.object(orchestration, 'run_auto_merge', merge), \
                mock.patch.object(orchestration, 'run_pr_feedback_check',
                                  check), \
                mock.patch.object(self.sup, '_act_on_next_step_locked'):
            with self.sup._state_lock:
                self._reap(drain=False)
                # Under the lock nothing ran; the ticket is marked busy.
                self.assertEqual((merge_free, check_free), ([], []))
                self.assertIn(TID, self.sup._offlock_busy)
            self.sup._drain_offlock()
        self.assertEqual((merge_free, check_free), ([True], [True]))
        self.assertNotIn(TID, self.sup._offlock_busy)

    def test_the_flow_trigger_runs_with_the_lock_released(self):
        self._ticket()
        free, trigger = self._watched('flow_trigger')
        ran = []

        def _bash(item, ctx, *a, **kw):
            ran.append(item.get('script'))
            return orchestration.StepResult(
                'bash', orchestration.OK, '', False, 0)

        entry = self._entry('STEP_4')
        entry['phase'] = 'IMPLEMENT'
        skip = router_step.Inspector(True, 'skip', '', '')

        def _post_spawn(phase_arg, tid, log_file, text, **kw):
            with open(log_file, 'a') as fh:
                fh.write('2026-10-01T00:00:02Z|META|phase-result|info|'
                         '{"phase":"IMPLEMENT","claimed_verdict":"PASS",'
                         '"parse_status":"ok"}\n')
            return router_step.PostSpawn(True, 'complete', '')

        with mock.patch.object(orchestration, 'run_flow_trigger', trigger), \
                mock.patch.object(orchestration, 'run_bash_item', _bash), \
                mock.patch.object(router_step, 'post_spawn',
                                  side_effect=_post_spawn), \
                mock.patch.object(router_step, 'inspector',
                                  return_value=skip), \
                mock.patch.object(self.sup, 'spawn_phase') as spawn_phase:
            with self.sup._state_lock:
                self.sup._advance_phase_dispatch_locked(
                    TID, entry, 0, 'exit')
                self.assertEqual(free, [])
                # The local scripts did run under the lock, as before.
                self.assertTrue(ran)
                spawn_phase.assert_not_called()
            self.sup._drain_offlock()
        self.assertEqual(free, [True])
        self.assertEqual([c[0][1] for c in spawn_phase.call_args_list],
                         ['STEP_4_5'])

    def test_a_busy_ticket_is_not_dispatched_again(self):
        self._ticket()
        with mock.patch.object(orchestration, 'run_auto_merge') as merge:
            self._reap(drain=False)
            with mock.patch.object(sup_mod._preamble_mod,
                                   'run_preamble') as preamble:
                self.assertFalse(
                    self.sup._dispatch_phase_locked(TID, 'queued'))
            preamble.assert_not_called()
            merge.assert_not_called()

    def test_fleetd_does_not_exit_for_an_update_while_work_is_parked(self):
        self._ticket()
        with mock.patch.object(orchestration, 'run_auto_merge'):
            self._reap(drain=False)
        self.assertTrue(self.sup._version_exit_blocker())

    def test_a_restart_before_the_drain_runs_the_merge_once(self):
        self._ticket()
        self._reap(drain=False)
        self.assertEqual(self._gh_calls('pr merge'), [])
        record = post_dispatch.open_for(self.state_dir, TID)
        self.assertEqual(
            [i['name'] for i in post_dispatch.pending(record)],
            ['auto-merge', post_dispatch.FEEDBACK_NAME])
        # fleetd stops here. A new one finds the record and finishes it.
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'again.pid'))
        self._resume()
        self.assertEqual(self._gh_calls('pr merge'),
                         ['pr merge 12 --squash --match-head-commit '
                          + _merge_rule.SHA])
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        # And a second start has nothing left to do.
        self._resume()
        self.assertEqual(len(self._gh_calls('pr merge')), 1)

    def test_a_restart_after_the_merge_does_not_merge_again(self):
        self._ticket()
        self._reap(drain=False)
        record = post_dispatch.open_for(self.state_dir, TID)
        merge = post_dispatch.pending(record)[0]
        post_dispatch.mark(str(self.state_dir), TID, record, merge['key'],
                           orchestration.OK)
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'again.pid'))
        self._resume()
        self.assertEqual(self._gh_calls('pr merge'), [])
        # The check still ran, and decided the route.
        self.assertTrue(self._gh_calls('pr view 12 --json state'))
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))

    # ── a superseded ticket runs no network item ────────────────────────────

    def _supersede(self):
        """What a restart or a stop of the ticket leaves: a fence at the
        record's generation."""
        (self.state_dir / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': 1}))

    def test_a_ticket_superseded_before_the_run_calls_nothing(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self._supersede()
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertNotIn('|META|pr-auto-merge|', self._log())
        self.assertRegex(
            self._log(), r'\|META\|post-dispatch\|warn\|stale record of '
            r'STEP_4_6 gen=1 closed: generation 1 is superseded '
            r'\(fence at 1\); not run: auto-merge, ')
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        self.assertNotIn(TID, self.sup._offlock_busy)
        act.assert_not_called()

    def test_a_ticket_moved_on_before_the_run_calls_nothing(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_2')
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertIn('the ticket is at STEP_2', self._log())
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_a_ticket_superseded_inside_the_merge_item_is_not_merged(self):
        # The item's own first call (the live look at the pull request) is
        # under way when the ticket is restarted.
        self._ticket()
        real = orchestration.read_pr_live

        def _live(*args, **kwargs):
            answer = real(*args, **kwargs)
            self._supersede()
            return answer

        with mock.patch.object(orchestration, 'read_pr_live', _live), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertTrue(self._gh_calls('pr view 12'))
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertEqual(self._gh_calls('api user'), [])
        log = self._log()
        self.assertRegex(
            log, r'\|META\|pr-auto-merge\|warn\|superseded: generation 1 is '
            r'superseded \(fence at 1\), not merging 12\n')
        self.assertNotIn('|META|pr-auto-merge|done|', log)
        self.assertIn('stale record of STEP_4_6', log)
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_a_ticket_superseded_after_the_merge_runs_no_later_item(self):
        self._ticket()
        real = orchestration.run_auto_merge

        def _merge(*args, **kwargs):
            answer = real(*args, **kwargs)
            self._supersede()
            return answer

        with mock.patch.object(orchestration, 'run_auto_merge', _merge), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertEqual(len(self._gh_calls('pr merge')), 1)
        # The feedback check did not go to the network.
        self.assertEqual(self._gh_calls('api user'), [])
        self.assertEqual(self._gh_calls('auth status'), [])
        self.assertRegex(self._log(), r'not run: [^\n]*pr-feedback')
        act.assert_not_called()

    # ── a stop or a cancel during the off-lock window ───────────────────────

    def _stop(self):
        (self.state_dir / 'stop-TEST-1.json').write_text(
            json.dumps({'tickets': [TID]}))

    def test_a_stop_while_the_job_is_parked_calls_nothing(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self._stop()
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertRegex(self._log(), r'stale record of STEP_4_6 [^\n]*'
                         r'the ticket is stopped[^\n]*not run: auto-merge')
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_a_stop_while_the_merge_item_runs_stops_the_merge(self):
        self._ticket()
        real = orchestration.read_pr_live

        def _live(*args, **kwargs):
            answer = real(*args, **kwargs)
            self._stop()
            return answer

        with mock.patch.object(orchestration, 'read_pr_live', _live), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertEqual(self._gh_calls('api user'), [])
        self.assertRegex(self._log(), r'\|META\|pr-auto-merge\|warn\|'
                         r'superseded: the ticket is stopped[^\n]*, '
                         r'not merging 12\n')
        act.assert_not_called()

    def _cancelled(self, seen):
        def _manifest(tid, **kwargs):
            seen.append(kwargs.get('repos_root'))
            return {'stage': 'Canceled'}
        return _manifest

    def test_a_cancel_while_the_job_is_parked_calls_nothing(self):
        self._ticket()
        seen = []
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            with mock.patch.object(sup_mod._gate_hold_mod,
                                   '_read_ticket_manifest',
                                   self._cancelled(seen)):
                self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertIn('the ticket is cancelled', self._log())
        # The manifest is looked up under the ticket's own root.
        self.assertEqual(set(seen), {str(self.tickets)})
        act.assert_not_called()

    def test_a_cancel_while_the_merge_item_runs_stops_the_merge(self):
        self._ticket()
        real = orchestration.read_pr_live
        patches = []

        def _live(*args, **kwargs):
            answer = real(*args, **kwargs)
            patch = mock.patch.object(
                sup_mod._gate_hold_mod, '_read_ticket_manifest',
                self._cancelled([]))
            patch.start()
            patches.append(patch)
            return answer

        try:
            with mock.patch.object(orchestration, 'read_pr_live', _live), \
                    mock.patch.object(self.sup,
                                      '_act_on_next_step_locked') as act:
                self._reap(drain=False)
                self.sup._drain_offlock()
        finally:
            for patch in patches:
                patch.stop()
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertIn('superseded: the ticket is cancelled', self._log())
        act.assert_not_called()

    # ── a job that failed, or stopped with nothing stale, spawns nothing ────

    def _blocked(self, act):
        act.assert_called_once()
        decision = act.call_args[0][1]
        self.assertEqual(decision.kind, phase_mod.NEXT_TERMINAL)
        self.assertEqual(decision.gate_stop_code,
                         orchestration.GATE_STOP_POST_DISPATCH_BLOCKED)

    def test_a_job_that_raises_is_logged_and_spawns_nothing(self):
        self._ticket()

        def _boom(*args, **kwargs):
            raise RuntimeError('made-up failure with a /private/path')

        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            with mock.patch.object(post_dispatch, 'run_pending', _boom):
                self.sup._drain_offlock()
        self.assertRegex(self._log(), r'\|META\|post-dispatch\|warn\|'
                         r'off-lock items not run: RuntimeError\n')
        self.assertNotIn('/private/path', self._log())
        self._blocked(act)
        # The record is still there: the items run at the next dispatch.
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))
        self.assertNotIn(TID, self.sup._offlock_busy)

    def test_a_job_whose_record_is_gone_after_a_failure_spawns_nothing(self):
        self._ticket()

        def _boom(*args, **kwargs):
            post_dispatch.close(str(self.state_dir), TID)
            raise OSError('made-up')

        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            with mock.patch.object(post_dispatch, 'run_pending', _boom):
                self.sup._drain_offlock()
        self.assertIn('off-lock items not run: OSError', self._log())
        self._blocked(act)

    def test_an_item_that_says_superseded_with_nothing_stale_blocks(self):
        # The item saw a supersede the re-check under the lock does not
        # (a stop that was lifted again): no next step on a half-run record.
        self._ticket()

        def _merge(item, ctx, *a, **kw):
            return orchestration.StepResult(
                'auto_merge', orchestration.SUPERSEDED, 'made-up reason',
                False, None)

        with mock.patch.object(orchestration, 'run_auto_merge', _merge), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertRegex(self._log(), r'\|META\|post-dispatch\|warn\|'
                         r'STEP_4_6 auto_merge: stopped as superseded '
                         r'\(made-up reason\)')
        self._blocked(act)
        self.assertEqual(self._gh_calls('api user'), [])
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))

    # ── shutdown ────────────────────────────────────────────────────────────

    def test_a_shutdown_between_items_leaves_the_rest_for_the_next_start(self):
        self._ticket()
        real = orchestration.run_auto_merge

        def _merge(*args, **kwargs):
            answer = real(*args, **kwargs)
            self.sup._shutdown_event.set()
            return answer

        with mock.patch.object(orchestration, 'run_auto_merge', _merge), \
                mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._drain_offlock()
        self.assertEqual(len(self._gh_calls('pr merge')), 1)
        self.assertEqual(self._gh_calls('api user'), [])
        record = post_dispatch.open_for(self.state_dir, TID)
        self.assertEqual([i['name'] for i in post_dispatch.pending(record)],
                         [post_dispatch.FEEDBACK_NAME])
        act.assert_not_called()
        self.assertNotIn('stale record', self._log())

    def test_a_shutdown_before_the_drain_runs_no_job(self):
        self._ticket()
        with mock.patch.object(self.sup, '_act_on_next_step_locked') as act:
            self._reap(drain=False)
            self.sup._shutdown_event.set()
            self.sup._drain_offlock()
        self.assertEqual(self._gh_calls(), [])
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))
        act.assert_not_called()

    def test_the_merge_path_refuses_on_its_own_when_told_it_is_stale(self):
        # The check is in the merge path, not only in its caller.
        self._ticket()
        with self.sup._state_lock:
            self._reap(drain=False)
        record = post_dispatch.open_for(self.state_dir, TID)
        ctx = self.sup._post_dispatch_ctx(TID, record)
        ctx['superseded'] = lambda: 'generation 1 is superseded (fence at 9)'
        result = orchestration.run_auto_merge({'kind': 'auto_merge'}, ctx)
        self.assertEqual(result.status, orchestration.SUPERSEDED)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def _resume(self):
        preamble = mock.Mock()
        preamble.action = 'continue'
        preamble.fields = {'LOG_FILE': str(self.log_file), 'HB_LOG_FILE': '',
                           'ENV_FILE': str(self.env_file)}
        no_retro = router_step.RetroCheck(False, (), False, True, '')
        sup_mod._store_record_position(str(self.state_dir), TID, 'STEP_4_6')
        with mock.patch.object(sup_mod._preamble_mod, 'run_preamble',
                               return_value=preamble), \
                mock.patch.object(self.sup, '_router_step_prescan_locked',
                                  return_value=False), \
                mock.patch.object(router_step, 'retro_check',
                                  return_value=no_retro), \
                mock.patch.object(self.sup, 'spawn_phase'), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal', return_value=[]):
            self.sup._dispatch_phase_locked(TID, 'orphan-reconcile')
            self.sup._drain_offlock()



# ── slice 5 review M3: a merge fleetd could not verify yet is retried ──────

class _Facts:
    """A flag-on recorder as the merge sees it: `loaded` False is before
    the first ledger read; `verified` is the control set."""

    def __init__(self, loaded=True):
        self.loaded = loaded
        self.verified = set()
        self.floor = None
        # fleetd's recorded lines, as the ledger keeps them across a
        # restart: `{'kind', 'line', 'at', 'generation'?}` per tid.
        self.lines = {}
        # merge-at-reviewed-commit (D7): fleetd's reads of the reviewed
        # pull requests, `(repo, number) -> [commit, base] or 'stale'`;
        self.reviewed = {}

    def loading(self):
        return not self.loaded

    def line_written(self, tid, kind, line, extra=None):
        entry = {'kind': kind, 'line': line,
                 'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}
        entry.update({k: v for k, v in (extra or {}).items()
                      if k in ('generation', 'pr_repo', 'pr_number',
                               'code')})
        self.lines.setdefault(tid, []).append(entry)

    def line_notes(self, tid, kind):
        if not self.loaded:
            return None
        return [dict(e) for e in self.lines.get(tid, [])
                if e['kind'] == kind]

    def line_tickets(self, kind):
        if not self.loaded:
            return None
        return sorted(t for t, es in self.lines.items()
                      if any(e['kind'] == kind for e in es))

    def epoch_floor(self, tid):
        return self.floor if self.loaded else None

    def merge_facts(self, tid):
        if not self.loaded:
            return None
        return {'mode': '', 'class': '', 'outcomes': [],
                'branch': {'ticket': 'feat', 'base': 'main',
                           'integration': ''},
                'prs_verified': sorted(self.verified), 'pr_settled': {},
                'epoch_since': '2026-01-01T00:00:00Z',
                'reviewed': [[repo, number] + (
                    [value] if value == 'stale' else list(value))
                    for (repo, number), value in self.reviewed.items()]}

    def reviewed_seen(self, tid, repo, number, commit, base, oid,
                      live_base, inactive_ok=False):
        if not self.loaded:
            return ''
        if (repo, number) not in self.reviewed or self.reviewed[
                (repo, number)] not in ([commit, base], 'stale'):
            self.reviewed[(repo, number)] = (
                [commit, base] if (oid, live_base) == (commit, base)
                else 'stale')
        return 'stale' if self.reviewed[(repo, number)] == 'stale' else (
            'match')

    def verify_for_use(self, tid, repo, number, timeout=30,
                       inactive_ok=False):
        if self.loaded and (repo, number) in self.verified:
            return 'verified', None
        return getattr(self, 'settled_code', 'PR_UNVERIFIED'), None

    def spawn_positions(self, tid):
        # The ledger's `phase-spawn` records (round 4, R4-1).
        if not self.loaded:
            return None
        return list(getattr(self, 'spawns', []))

    def __getattr__(self, name):
        # Every other recorder hook the supervisor calls: nothing to do.
        return lambda *a, **k: None


class DeferredMergeTest(_Base):
    """A STEP_4_6 merge skipped with PR_UNVERIFIED is tried again from the
    cycle (`Supervisor._merge_deferred_pass`), with a back-off and a
    maximum age, and never with the flag off."""

    PAIR = ('acme/web', 12)
    MERGE = ('pr merge 12 --repo acme/web --squash --match-head-commit '
             + _merge_rule.SHA)

    def setUp(self):
        super().setUp()
        self.facts = _Facts()
        self.sup._facts = self.facts
        # The recorder's line seam, as `control_facts_start` installs it.
        sup_mod._control_lines.install(
            lambda tid, kind, line, extra: self.facts.line_written(
                tid, kind, line, extra),
            lambda tid, kind: self.facts.line_notes(tid, kind))
        self.addCleanup(sup_mod._control_lines.uninstall)
        # The log dir is the tickets' (a restarted fleetd builds the log
        # path from it).
        env = mock.patch.dict(os.environ, {
            'FLEET_PIPELINE_LOG_DIR': str(self.tickets / 'logs')})
        env.start()
        self.addCleanup(env.stop)
        self._ticket(case='one-repo')
        self.pr_json.write_text(json.dumps(
            {'headRefName': 'feat', 'state': 'OPEN', 'baseRefName': 'main',
             'isCrossRepository': False, 'comments': []}))

    def _later(self, seconds):
        entry = self.sup._merge_deferred[TID]
        return entry['next'] + seconds

    def test_a_pull_request_verified_later_is_merged(self):
        self._reap()
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: ', self._log())
        self.assertIn('|META|pr-auto-merge|info|deferred: ', self._log())
        entry = self.sup._merge_deferred[TID]
        self.assertEqual(entry['generation'], 1)
        # Not due yet: nothing is tried.
        self.sup._merge_deferred_pass(now=entry['next'] - 1)
        self.assertEqual(self._gh_calls('pr '), [])
        self.facts.verified.add(self.PAIR)
        self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])
        self.assertIn('|META|pr-auto-merge|done|12', self._log())
        self.assertNotIn(TID, self.sup._merge_deferred)

    def test_a_retry_that_still_waits_backs_off_and_writes_nothing(self):
        self._reap()
        lines = self._log().count('|META|pr-auto-merge|')
        now = self._later(1)
        self.sup._merge_deferred_pass(now=now)
        entry = self.sup._merge_deferred[TID]
        self.assertEqual(entry['delay'], 2 * sup_mod.MERGE_DEFER_FIRST_S)
        self.assertEqual(entry['next'], now + entry['delay'])
        self.assertEqual(self._log().count('|META|pr-auto-merge|'), lines)
        for _ in range(10):
            self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self.sup._merge_deferred[TID]['delay'],
                         sup_mod.MERGE_DEFER_MAX_S)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_a_superseded_ticket_is_never_merged(self):
        self._reap()
        (self.state_dir / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': 1}))
        self.facts.verified.add(self.PAIR)
        self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertNotIn(TID, self.sup._merge_deferred)

    def test_a_new_dispatch_ends_the_entry_at_its_first_spawn(self):
        # R5-1: a dispatch alone ends nothing (it may resume at STEP_5); a
        # spawn of a new run (STEP_4_5 at a later generation) does.
        self._reap()
        self.sup._facts_first_dispatch(TID, {}, str(self.log_file))
        self.assertIn(TID, self.sup._merge_deferred)
        self.sup._facts_spawned(TID, 'STEP_5', None, 2)
        self.assertIn(TID, self.sup._merge_deferred)
        self.sup._facts_spawned(TID, 'STEP_4_5', None, 3)
        self.assertNotIn(TID, self.sup._merge_deferred)

    def test_a_busy_ticket_waits(self):
        self._reap()
        self.facts.verified.add(self.PAIR)
        with mock.patch.object(self.sup._children, 'get',
                               return_value={'pid': 1}):
            self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertIn(TID, self.sup._merge_deferred)
        self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])

    def test_another_answer_ends_the_entry(self):
        self._reap()
        self.facts.verified.add(self.PAIR)
        self._pr(state='CLOSED')
        self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertNotIn(TID, self.sup._merge_deferred)

    def test_after_the_maximum_age_one_line_and_one_notice(self):
        self._reap()
        entry = self.sup._merge_deferred[TID]
        entry['first'] -= sup_mod.MERGE_DEFER_MAX_AGE_S
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=self._later(1))
            self.sup._merge_deferred_pass(now=10 ** 12)
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertNotIn(TID, self.sup._merge_deferred)
        self.assertEqual(self._log().count(
            '|META|pr-auto-merge|warn|left for a person: the pull request '
            'was never verified by fleetd in 24h'), 1)
        self.assertEqual(len(posted), 1)
        self.assertEqual(posted[0][0], TID)
        self.assertIn('left for a person', posted[0][1])

    def test_a_restart_replays_the_open_record_and_defers_again(self):
        self._reap(drain=False)
        self.assertIsNotNone(post_dispatch.open_for(self.state_dir, TID))
        # fleetd stops before the merge ran. A new one has not read its
        # ledger yet when the record is resumed.
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'again.pid'))
        self.facts.loaded = False   # the ledger (and its notes) kept
        self.sup._facts = self.facts
        OffLockTest._resume(self)
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertIn("fleetd's facts are not read yet", self._log())
        self.assertIn(TID, self.sup._merge_deferred)
        # Nothing is tried before the ledger is read.
        self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.facts.loaded = True
        self.facts.verified.add(self.PAIR)
        self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])

    # ── a restart rebuilds the set from the merge-attempt notes ────────────

    def _merge_notes(self):
        return [e for e in self.facts.lines.get(TID, [])
                if e['kind'] == 'merge-attempt']

    def _restart(self):
        self.sup = sup_mod.Supervisor(
            state_dir=str(self.state_dir),
            pidfile=str(self.state_dir / 'again.pid'))
        self.sup._facts = self.facts

    def test_the_note_text_the_rebuild_matches_is_stable(self):
        self._reap()
        notes = self._merge_notes()
        self.assertTrue(notes[-2]['line'].startswith(
            'META|pr-auto-merge|skip|PR_UNVERIFIED: '), notes)
        self.assertTrue(notes[-1]['line'].startswith(
            'META|pr-auto-merge|info|deferred: '), notes)
        self.assertEqual([n.get('generation') for n in notes[-2:]], [1, 1])
        self.assertTrue(notes[-1]['line'].startswith(
            sup_mod.MERGE_DEFER_DEFERRED_LINE))
        self.assertTrue(notes[-2]['line'].startswith(
            sup_mod._merge_defer_skip_line()))

    def test_a_restart_after_the_record_closed_rebuilds_and_merges(self):
        self._reap()
        self.assertIsNone(post_dispatch.open_for(self.state_dir, TID))
        # Where the preamble writes the ticket's env file (ticket_tmp_path).
        (self.root / 'scratch' / f'ticket-auto-{TID}-env.sh').write_text(
            self.env_file.read_text())
        deferred_at = self._merge_notes()[-1]['at']
        self._restart()
        self.assertEqual(self.sup._merge_deferred, {})
        # Not read yet: nothing rebuilt, nothing tried.
        self.facts.loaded = False
        self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self.sup._merge_deferred, {})
        self.facts.loaded = True
        with mock.patch.object(self.sup, '_merge_deferred_try') as tried:
            self.sup._merge_deferred_pass(now=time.time())
        entry = self.sup._merge_deferred[TID]
        self.assertEqual(entry['generation'], 1)
        self.assertEqual(time.strftime('%Y-%m-%dT%H:%M:%SZ',
                                       time.gmtime(entry['first'])),
                         deferred_at)
        tried.assert_called_once()
        # A later verified retry merges.
        self.facts.verified.add(self.PAIR)
        self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])
        self.assertNotIn(TID, self.sup._merge_deferred)
        # The next start finds the merge as the last note: nothing again.
        self._restart()
        self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self.sup._merge_deferred, {})
        self.assertEqual(len(self._gh_calls('pr merge')), 1)

    def test_a_restart_past_the_maximum_age_gives_the_one_notice_once(self):
        self._reap()
        old = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(
            time.time() - sup_mod.MERGE_DEFER_MAX_AGE_S - 3600))
        for note in self._merge_notes():
            note['at'] = old
        posted = []
        for _ in range(2):
            self._restart()
            with mock.patch.object(self.sup, '_notify_control',
                                   lambda t, x: posted.append((t, x)) or True):
                self.sup._merge_deferred_pass(now=time.time())
                self.sup._merge_deferred_pass(now=time.time() + 10 ** 6)
        self.assertEqual(len(posted), 1, posted)
        self.assertIn('left for a person', posted[0][1])
        self.assertEqual(self._log().count('|META|pr-auto-merge|warn|left '
                                           'for a person'), 1)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_the_rebuild_adds_nothing_it_cannot_judge(self):
        self._reap()
        notes = self._merge_notes()
        cases = (
            ('no generation', lambda: notes[-1].pop('generation')),
            ('bad time', lambda: [n.__setitem__('at', 'soon')
                                  for n in notes]),
            ('earlier epoch', lambda: setattr(self.facts, 'floor', 1)),
            ('new run', lambda: sup_mod._store_record_position(
                str(self.state_dir), TID, 'STEP_2')),
            ('fenced', lambda: (self.state_dir / f'{TID}-fence').write_text(
                json.dumps({'fenced_generation': 1}))),
        )
        saved = [dict(n) for n in notes]
        for name, spoil in cases:
            with self.subTest(case=name):
                notes[:] = [dict(n) for n in saved]
                self.facts.lines[TID] = list(
                    e for e in self.facts.lines[TID]
                    if e['kind'] != 'merge-attempt') + notes
                self.facts.floor = None
                (self.state_dir / f'{TID}-fence').unlink(missing_ok=True)
                sup_mod._store_record_position(str(self.state_dir), TID,
                                               'STEP_6')
                spoil()
                self.facts.verified.add(self.PAIR)
                self._restart()
                self.sup._merge_deferred_pass(now=time.time())
                self.assertEqual(self.sup._merge_deferred, {})
                self.assertEqual(self._gh_calls('pr merge'), [])

    def test_flag_off_rebuilds_nothing(self):
        self._reap()
        self._restart()
        self.sup._facts = None
        self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self.sup._merge_deferred, {})
        self.assertFalse(self.sup._merge_deferred_rebuilt)

    # ── round 2 (R2-2 and nits) ─────────────────────────────────────────────

    def _due(self, tids):
        for tid in tids:
            self.sup._merge_deferred[tid] = {
                'log_file': str(self.log_file), 'hb_log_file': '',
                'env_file': str(self.env_file), 'generation': 1,
                'first': time.time(), 'delay': 60.0, 'next': 0.0}

    def test_a_pass_tries_at_most_two_round_robin(self):
        tids = ['TEST-1', 'TEST-2', 'TEST-3', 'TEST-4', 'TEST-5']
        self._due(tids)
        tried = []
        with mock.patch.object(self.sup, '_merge_deferred_try',
                               side_effect=lambda t, e, n:
                               tried.append(t) or True):
            for _ in range(3):
                self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(sup_mod.MERGE_DEFER_PER_PASS, 2)
        self.assertEqual(tried, ['TEST-1', 'TEST-2', 'TEST-3', 'TEST-4',
                                 'TEST-5', 'TEST-1'])

    def test_a_busy_or_stale_entry_does_not_use_a_slot(self):
        self._due(['TEST-1', 'TEST-2', 'TEST-3'])
        seen = []
        with mock.patch.object(self.sup, '_merge_deferred_try',
                               side_effect=lambda t, e, n:
                               seen.append(t) or t != 'TEST-1'):
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(seen, ['TEST-1', 'TEST-2', 'TEST-3'])

    def test_a_shutdown_stops_the_pass(self):
        self._due(['TEST-1', 'TEST-2'])
        tried = []

        def _try(tid, entry, now):
            tried.append(tid)
            self.sup._shutdown_event.set()
            return True
        with mock.patch.object(self.sup, '_merge_deferred_try',
                               side_effect=_try):
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(tried, ['TEST-1'])

    def test_a_ticket_busy_for_good_still_ages_out(self):
        self._reap()
        self.sup._merge_deferred[TID]['first'] -= (
            sup_mod.MERGE_DEFER_MAX_AGE_S)
        posted = []
        with mock.patch.object(self.sup._children, 'get',
                               return_value={'pid': 1}), \
                mock.patch.object(self.sup, '_notify_control',
                                  lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(len(posted), 1)
        self.assertNotIn(TID, self.sup._merge_deferred)

    def test_the_last_answer_is_in_the_notice(self):
        self._reap()
        self.sup._merge_deferred_pass(now=self._later(1))   # still waits
        entry = self.sup._merge_deferred[TID]
        self.assertTrue(entry['last'].startswith('PR_UNVERIFIED: '))
        entry['last'] = ('PR_UNVERIFIED: PR 12: the log names no repository '
                         'for it, so fleetd cannot verify it; the merge waits')
        entry['first'] -= sup_mod.MERGE_DEFER_MAX_AGE_S
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=self._later(1))
        # R5-6: the notice names the code only; the answer's text (which
        # can carry what a worker wrote) stays out of it.
        self.assertIn('Last answer: PR_UNVERIFIED.', posted[0][1])
        self.assertNotIn('the log names no repository', posted[0][1])

    def test_a_replayed_record_keeps_the_noted_start(self):
        self._reap()
        old = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(
            time.time() - 5 * 3600))
        for note in self._merge_notes():
            note['at'] = old
        self._restart()
        record = {'log_file': str(self.log_file), 'hb_log_file': '',
                  'env_file': str(self.env_file), 'generation': 1}
        # The replayed merge writes its skip again, then the result lands.
        self.facts.line_written(TID, 'merge-attempt',
                                'META|pr-auto-merge|skip|PR_UNVERIFIED: x',
                                {'generation': 1})
        self.sup._merge_deferred_note(TID, record, [orchestration.StepResult(
            'auto_merge', orchestration.SKIPPED, 'PR_UNVERIFIED: x', False,
            None)])
        entry = self.sup._merge_deferred[TID]
        self.assertEqual(time.strftime('%Y-%m-%dT%H:%M:%SZ',
                                       time.gmtime(entry['first'])), old)
        # No second `deferred:` line for the same deferral.
        self.assertEqual(self._log().count('|META|pr-auto-merge|info|'
                                           'deferred: '), 1)

    def test_flag_off_never_defers(self):
        self.sup._facts = None
        real_ctx = self.sup._post_dispatch_ctx

        def _ctx(tid, record):
            ctx = real_ctx(tid, record)
            ctx['control_facts'] = _NoFacts()
            return ctx
        with mock.patch.object(self.sup, '_post_dispatch_ctx',
                               side_effect=_ctx):
            self._reap()
        self.assertIn('|META|pr-auto-merge|skip|PR_UNVERIFIED: ', self._log())
        self.assertEqual(self.sup._merge_deferred, {})
        self.assertNotIn('deferred:', self._log())
        self.sup._merge_deferred_pass(now=10 ** 12)
        self.assertEqual(self._gh_calls('pr merge'), [])

    # ── rounds 3 and 4 (R3-1 .. R3-3, R4-1 .. R4-8 and the nits) ────────────

    GIVEN_UP = f'{TID}:acme/web:12:2026-01-01T00:00:00Z'

    def _runs(self, repo='acme/web', number=12):
        (self.state_dir / 'runs.jsonl').write_text(json.dumps(
            {'kind': 'run', 'tid': TID, 'pr': {'repo': repo, 'pr': number},
             'ended_at': time.strftime('%Y-%m-%dT%H:%M:%SZ',
                                       time.gmtime())}) + '\n')

    def _age_out(self, by=None):
        self.sup._merge_deferred[TID]['first'] -= (
            by or sup_mod.MERGE_DEFER_MAX_AGE_S)
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=self._later(1))
        return posted

    def test_a_give_up_sets_the_mark_and_the_notice_says_what_to_do(self):
        self._reap()
        # runs.jsonl (any process can write it) names another pull request:
        # the pair is fleetd's own reading of the log (R4-3).
        self._runs(repo='acme/evil', number=99)
        posted = self._age_out()
        self.assertEqual(len(posted), 1)
        text = posted[0][1]
        self.assertIn('(acme/web#12, as the ticket log names it', text)
        self.assertNotIn('acme/evil', text)
        self.assertIn('stays in Review', text)
        self.assertIn('blocked-by dependents stay held', text)
        self.assertIn('merge acme/web#12', text)
        self.assertIn('within about 15 minutes', text)
        self.assertNotIn('about 10 minutes', text)
        self.assertIn(f'/ticket-cancel {TID}', text)
        # R4-5: a cancelled blocker never releases its dependents.
        self.assertIn('A cancelled ticket does not release its blocked-by '
                      'dependents', text)
        mark = self.sup._merge_given_up[TID]
        self.assertEqual((mark['generation'], mark['pair']),
                         (1, ('acme/web', 12)))
        last, told = self._merge_notes()[-2:]
        self.assertTrue(last['line'].startswith(sup_mod.MERGE_GIVEN_UP_LINE),
                        last)
        self.assertEqual((last.get('generation'), last.get('pr_repo'),
                          last.get('pr_number'), last.get('code')),
                         (1, 'acme/web', 12, 'PR_UNVERIFIED'))
        # R6-6: the notice was sent, and the notes say so.
        self.assertEqual((told['line'], told.get('generation')),
                         (sup_mod.MERGE_GIVEN_UP_TOLD_LINE + 'PR_UNVERIFIED',
                          1))
        self.assertTrue(mark['told'])
        # R6-1: the person's fallback step is the observation, never the
        # `META|manual-merge` line an observation outranks.
        self.assertIn('merge-poll.sh --observe TEST-7 acme/web 12 ', text)
        self.assertNotIn('manual-merge', text)

    def test_a_retry_that_ends_in_a_stop_also_sets_the_mark(self):
        self._reap()
        self.facts.verified.add(self.PAIR)
        (self.root / 'merge.fail').write_text('')
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=self._later(1))
        self.assertNotIn(TID, self.sup._merge_deferred)
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))
        self.assertEqual(len(posted), 1)
        self.assertIn('(acme/web#12', posted[0][1])
        self.assertIn('stays in Review', posted[0][1])

    def test_no_pair_in_the_log_says_merge_poll_cannot_close_it(self):
        # R4-4: the log names no repository for the pull request.
        lines = self.log_file.read_text().splitlines(True)
        # The spawn's line offset moves with the lines taken out before it,
        # or post-spawn's anchor would fall outside the bracket read.
        self.entry_offset -= sum('|META|pr-created|' in line
                                 for line in lines[:self.entry_offset])
        self.log_file.write_text(''.join(
            line for line in lines if '|META|pr-created|' not in line))
        self._reap()
        self.assertIn('the log names no repository', self._log())
        posted = self._age_out()
        self.assertEqual(len(posted), 1)
        text = posted[0][1]
        self.assertIn('merge-poll sweep cannot close', text)
        # R6-1: the one step that releases the dependents records a merge
        # observation (`ticket_pipeline_merge_state` reads observations
        # before a `META|manual-merge` line), with the paths fleetd itself
        # names, shell-quoted.
        runs = self.state_dir / 'runs.jsonl'
        self.assertIn(f'merge-poll.sh --observe {TID} OWNER/REPO NUMBER '
                      f'{runs}`', text)
        self.assertIn(f'plog.sh --log-file {self.log_file} META pr-created '
                      f'info \'{{"pr":NUMBER,"repo":"OWNER/REPO"}}\'', text)
        self.assertNotIn('manual-merge', text)
        self.assertNotIn('flow-run.sh', text)
        self.assertNotIn('moves', text.split('--observe')[0])
        self.assertIsNone(self.sup._merge_given_up[TID]['pair'])
        self.assertNotIn('pr_repo', self._merge_notes()[-2])
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], '')

    def test_a_path_with_other_characters_is_a_placeholder(self):
        # R6 nit: a log dir with a space or a quote never breaks the
        # command into other words (this module does not quote for a
        # shell: a plain path as it is, else a placeholder).
        with mock.patch.object(sup_mod, '_pipeline_log_path',
                               return_value=Path("/a b/it's.log")), \
                mock.patch.object(self.sup, '_merge_poll_runs_file',
                                  return_value=Path('/r;s/runs.jsonl')):
            text = self.sup._merge_given_up_advice(TID, None, 'Review', '')
        self.assertIn('--log-file <ticket log> META', text)
        self.assertIn('NUMBER <runs file>`', text)
        self.assertNotIn("it's", text)
        self.assertNotIn('r;s', text)
        self.assertEqual(sup_mod._merge_notice_path('/a/b-c_d.e+f', 'x'),
                         '/a/b-c_d.e+f')

    def test_the_mark_reaches_the_merge_poll_sweep(self):
        self._reap()
        self._age_out()
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], self.GIVEN_UP)
        self.assertIn('MERGE_POLL_CONTROL_GIVEN_UP',
                      sup_mod.MERGE_POLL_CONTROL_SETTINGS)
        # An unknown `since` is left out (the mark stays).
        with mock.patch.object(self.facts, 'merge_facts',
                               return_value={'epoch_since': ''}):
            self.assertEqual(self.sup._merge_poll_given_up_env(), '')
        self.assertIn(TID, self.sup._merge_given_up)
        # The candidates cannot be read: the name is still set (R4 nit).
        with mock.patch.object(sup_mod, '_merge_poll_control_pairs',
                               side_effect=OSError('boom')):
            env = self.sup._merge_poll_control_env(
                self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], self.GIVEN_UP)
        # A fence that supersedes the give-up drops the mark.
        (self.state_dir / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': 1}))
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], '')
        self.assertNotIn(TID, self.sup._merge_given_up)

    def test_the_mark_ends_only_at_a_spawn_of_a_new_run(self):
        # R4-1, R4-7: one rule in memory and on rebuild.
        self._reap()
        self._age_out()
        self.sup._facts_first_dispatch(TID, {}, str(self.log_file))
        self.assertIn(TID, self.sup._merge_given_up)
        for step, generation in (('STEP_5', 2), ('STEP_5_5', 3),
                                 ('STEP_6', 4), ('STEP_1', 1)):
            with self.subTest(step=step, generation=generation):
                self.sup._facts_spawned(TID, step, None, generation)
                self.assertIn(TID, self.sup._merge_given_up)
        self.sup._facts_spawned(TID, 'STEP_1', None, 5)
        self.assertNotIn(TID, self.sup._merge_given_up)

    def test_a_restart_rebuilds_the_mark_from_the_notes(self):
        self._reap()
        self._age_out()
        cases = (
            ('kept', [], None, None, True),
            ('later STEP_5 spawn keeps', [('STEP_5', 2), ('STEP_6', 3)],
             None, None, True),
            ('equal generation keeps', [('STEP_1', 1), ('STEP_4_6', 1)],
             None, None, True),
            ('STEP_1 spawn drops', [('STEP_5', 2), ('STEP_1', 3)],
             None, None, False),
            ('STEP_4 spawn drops', [('STEP_4', 2)], None, None, False),
            ('earlier epoch', [], 1, None, False),
            ('fenced', [], None, 1, False),
        )
        for name, spawns, floor, fence, kept in cases:
            with self.subTest(case=name):
                self.facts.floor = floor
                self.facts.spawns = spawns
                (self.state_dir / f'{TID}-fence').unlink(missing_ok=True)
                if fence:
                    (self.state_dir / f'{TID}-fence').write_text(
                        json.dumps({'fenced_generation': fence}))
                self._restart()
                self.sup._merge_deferred_pass(now=time.time())
                self.assertEqual(TID in self.sup._merge_given_up, kept)
                if kept:
                    self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                                     ('acme/web', 12))
                self.assertEqual(self.sup._merge_deferred, {})

    def test_a_settled_code_on_a_deferred_ticket_gives_up_once(self):
        # R4-2: the worker left the merge to fleetd; fleetd's first merge
        # answer is PR_BRANCH_CHANGED, not PR_UNVERIFIED.
        with open(self.log_file, 'a') as fh:
            fh.write('2026-10-01T00:00:01Z|META|uat-decision|info|'
                     'trigger=pr-review-pass-merge-pending; merge deferred '
                     'to fleetd: PR_UNVERIFIED\n')
        self.facts.settled_code = 'PR_BRANCH_CHANGED'
        self._reap()
        self.assertIn('|META|pr-auto-merge|skip|PR_BRANCH_CHANGED', self._log())
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
            self.sup._merge_deferred_pass(now=time.time() + 10 ** 6)
        self.assertEqual(len(posted), 1)
        self.assertIn('PR_BRANCH_CHANGED', posted[0][1])
        self.assertIn('stays in Review', posted[0][1])
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))
        self.assertEqual(self._log().count(sup_mod.MERGE_GIVEN_UP_LINE), 1)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_a_settled_code_without_the_workers_deferral_is_left_alone(self):
        self.facts.settled_code = 'PR_BRANCH_CHANGED'
        self._reap()
        self.assertNotIn(TID, self.sup._merge_deferred)
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(posted, [])
        self.assertNotIn(TID, self.sup._merge_given_up)

    def test_a_mark_with_nothing_left_to_do_is_pruned(self):
        # R4-6: closed (stage Done), or its pull request observed closed:
        # neither the sweep's environment nor a restart carries it.
        self._reap()
        self._age_out()
        with mock.patch.object(sup_mod._gate_hold_mod,
                               '_read_ticket_manifest',
                               return_value={'stage': 'Done'}):
            env = self.sup._merge_poll_control_env(
                self.state_dir / 'runs.jsonl')
            self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], '')
            self.assertNotIn(TID, self.sup._merge_given_up)
            self._restart()
            self.sup._merge_deferred_pass(now=time.time())
            self.assertNotIn(TID, self.sup._merge_given_up)
        obs = sup_mod._control_state.path('merge-observations',
                                          self.state_dir)
        obs.parent.mkdir(parents=True, exist_ok=True)
        old = time.strftime('%Y-%m-%dT%H:%M:%SZ',
                            time.gmtime(time.time() - 20 * 86400))
        for state, at, kept in (
                ('merged', time.strftime('%Y-%m-%dT%H:%M:%SZ',
                                         time.gmtime()), True),
                ('merged', old, False),
                ('closed', old, False),
                # R5 nit: a `closed` seen before the current epoch began
                # (since 2026-01-01) says nothing of a reopen since.
                ('closed', '2025-12-01T00:00:00Z', True)):
            with self.subTest(state=state, at=at):
                obs.write_text(json.dumps(
                    {'kind': 'merge', 'tid': TID, 'repo': 'acme/web',
                     'pr': 12, 'state': state, 'observed_at': at}) + '\n')
                self._restart()
                self.sup._merge_deferred_pass(now=time.time())
                self.assertEqual(TID in self.sup._merge_given_up, kept)
                env = self.sup._merge_poll_control_env(
                    self.state_dir / 'runs.jsonl')
                self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'],
                                 self.GIVEN_UP if kept else '')

    # ── round 5 (R5-1 .. R5-7 and the nits) ─────────────────────────────────

    def _fence(self, generation):
        (self.state_dir / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': generation}))

    def test_a_kill_of_a_later_step_5_worker_keeps_the_entry(self):
        # R5-1: the deferral is at generation 1; the same dispatch's
        # STEP_5 worker (generation 2) is killed: fence at 2.
        self._reap()
        cases = (('STEP_5 worker killed', [('STEP_5', 2)], 2, True),
                 ('STEP_6 worker killed', [('STEP_5', 2), ('STEP_6#1', 3)],
                  3, True),
                 ('own generation fenced', [], 1, False),
                 # R6-4: no spawn row (it reaches the ledger after the
                 # spawn): the stored position (STEP_5 after this reap).
                 ('fence of no recorded spawn', [], 2, True),
                 ('new run killed', [('STEP_4_5', 2)], 2, False))
        for name, spawns, fence, kept in cases:
            with self.subTest(case=name):
                self.facts.spawns = spawns
                self._fence(fence)
                entry = self.sup._merge_deferred[TID]
                self.assertEqual(
                    self.sup._merge_deferred_stale(TID, entry) == '', kept)
                # A restart takes it up again by the same rule.
                saved = self.sup._merge_deferred
                self._restart()
                self.sup._merge_deferred_rebuild()
                self.assertEqual(TID in self.sup._merge_deferred, kept)
                self.sup._merge_deferred = saved

    def test_a_kill_of_a_later_step_5_worker_keeps_the_mark(self):
        self._reap()
        self._age_out()
        self.facts.spawns = [('STEP_5', 2)]
        self._fence(2)
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], self.GIVEN_UP)
        self._restart()
        self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))
        # A fence of a new run's worker ends it, live and on rebuild.
        self.facts.spawns = [('STEP_5', 2), ('STEP_1', 3)]
        self._fence(3)
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], '')
        self._restart()
        self.sup._merge_deferred_pass(now=time.time())
        self.assertNotIn(TID, self.sup._merge_given_up)

    def test_a_fence_with_no_spawn_row_reads_the_stored_position(self):
        # R6-4: a crash while STEP_5 (generation 2) runs, before its spawn
        # row reached the ledger, then a fence of 2: the store's position
        # (written when fleetd dispatched it) decides; a new run's ends it.
        self._reap()
        self._age_out()
        self.facts.spawns = []
        self._fence(2)
        for position, kept in (('STEP_5', True), ('STEP_6', True),
                               (phase_mod.sequence_position('STEP_5', 1),
                                True),
                               ('STEP_4_5', False), ('STEP_1', False)):
            with self.subTest(position=position):
                sup_mod._store_record_position(str(self.state_dir), TID,
                                               position)
                self.assertEqual(
                    self.sup._merge_fence_ends(TID, 1) == '', kept)
                self._restart()
                self.sup._merge_deferred_pass(now=time.time())
                self.assertEqual(TID in self.sup._merge_given_up, kept)

    def test_a_redispatch_keeps_the_entry_unless_it_starts_a_new_run(self):
        # R5-1: the entry ends at the first spawn of a new run, never at the
        # dispatch; a restart applies the same rule.
        for step, kept in (('STEP_5', True), ('STEP_5_5', True),
                           ('STEP_4_5', False), ('STEP_1', False)):
            with self.subTest(step=step):
                self._reap()
                self.facts.spawns = []
                self.sup._facts_first_dispatch(TID, {}, str(self.log_file))
                self.sup._facts_spawned(TID, step, None, 2)
                self.assertEqual(TID in self.sup._merge_deferred, kept)
                self.facts.spawns = [(step, 2)]
                self._restart()
                self.sup._merge_deferred_rebuild()
                self.assertEqual(TID in self.sup._merge_deferred, kept)

    def test_without_the_phase_module_a_sub_step_position_still_parses(self):
        # R5 nit: `STEP_5#1` is a STEP_5 spawn with or without the module.
        position = phase_mod.sequence_position('STEP_5', 1)
        with mock.patch.object(sup_mod, '_phase_mod', None):
            self.assertFalse(sup_mod.Supervisor._merge_given_up_ends(
                1, position, 3))
            self.assertTrue(sup_mod.Supervisor._merge_given_up_ends(
                1, phase_mod.sequence_position('STEP_1', 1), 3))
            self.assertEqual(sup_mod._merge_step(position), 'STEP_5')

    def _deferral_line(self):
        return ('2026-10-01T00:00:01Z|META|uat-decision|info|'
                'trigger=pr-review-pass-merge-pending; merge deferred '
                'to fleetd: PR_UNVERIFIED\n')

    def _record(self, generation=1):
        return {'log_file': str(self.log_file), 'hb_log_file': '',
                'env_file': str(self.env_file), 'generation': generation}

    def _answer(self, detail, status=None):
        return orchestration.StepResult(
            'auto_merge', status or orchestration.SKIPPED, detail, False,
            None)

    def _settle(self, detail, status=None):
        posted = []
        self.sup._merge_deferred_note(TID, self._record(),
                                      [self._answer(detail, status)])
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
        return posted

    def test_an_earlier_runs_deferral_line_gives_nothing_up(self):
        # R5-2, R6-3: only the lines the STEP_4_6 worker wrote count, from
        # fleetd's own position when it spawned it (the record's
        # `log_line_offset`); an earlier run's line is before it.
        self.log_file.write_text(self._deferral_line() + self._log())
        self.entry_offset = 1
        self.facts.settled_code = 'PR_BRANCH_CHANGED'
        self._reap()
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(posted, [])
        self.assertNotIn(TID, self.sup._merge_given_up)
        self.assertNotIn(sup_mod.MERGE_GIVEN_UP_LINE, self._log())

    def _no_bracket_log(self):
        """The log as a fleetd-dispatched STEP_4_6 worker leaves it: no
        `PR-REVIEW|pr-review|waiting|` line (fleetd opens no bracket for
        it), the worker's deferral line after fleetd's position."""
        kept = ''.join(
            line for line in self._log().splitlines(True)
            if '|PR-REVIEW|pr-review|waiting|' not in line)
        self.entry_offset = len(kept.splitlines())
        self.log_file.write_text(kept + self._deferral_line())

    def test_a_deferral_with_no_waiting_line_answers_review_not_ok(self):
        # R6-3: without the `waiting` line `phase-route.sh` answers
        # no-bracket, so fleetd's merge is PR_REVIEW_NOT_OK (the defect
        # that predates this change, flag off too). With the worker's
        # deferral among its own lines that is a give-up with a notice,
        # never a silent wait in Review.
        self._no_bracket_log()
        self._reap()
        self.assertIn('|META|pr-auto-merge|skip|PR_REVIEW_NOT_OK: PR review '
                      'route is not OK from a parsed PHASE_RESULT '
                      '(no-bracket)', self._log())
        self.assertNotIn(TID, self.sup._merge_deferred)
        self.assertEqual(self._log().count(sup_mod.MERGE_GIVEN_UP_LINE), 1)
        record = post_dispatch.open_for(str(self.state_dir), TID)
        self.assertIsNone(record)
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
            self.sup._merge_deferred_pass(now=time.time() + 10 ** 6)
        self.assertEqual(len(posted), 1)
        text = posted[0][1]
        self.assertIn('(PR_REVIEW_NOT_OK)', text)
        self.assertIn('check the review before merging', text)
        self.assertIn('If the review failed, the ticket does not close on '
                      'the merge', text)
        self.assertIn('merge acme/web#12', text)
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))
        self.assertEqual(self._gh_calls('pr merge'), [])

    def test_the_record_keeps_fleetds_position(self):
        # R6-3: the offset is stored with the record, so a replay after a
        # restart reads the same lines; an adopted worker has none.
        self._no_bracket_log()
        self._reap(drain=False)
        record = post_dispatch.open_for(str(self.state_dir), TID)
        self.assertEqual(record['log_line_offset'], self.entry_offset)
        self.assertTrue(self.sup._merge_worker_deferred(
            str(self.log_file), record['log_line_offset']))
        self.assertFalse(self.sup._merge_worker_deferred(
            str(self.log_file), len(self._log().splitlines())))

    def test_a_review_not_ok_without_the_workers_deferral_is_left_alone(self):
        # The worker did not leave the merge to fleetd: nothing waits.
        posted = self._settle('PR_REVIEW_NOT_OK: latest PR review terminal '
                              'is not done|OK')
        self.assertEqual(posted, [])
        self.assertNotIn(TID, self.sup._merge_given_up)

    def test_a_settled_give_up_survives_a_restart_before_the_pass(self):
        # R5-3: the line and the mark are written when the answer settles;
        # only the notice waits for the main loop.
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        self.facts.settled_code = 'PR_BRANCH_CHANGED'
        self._reap()
        self.assertEqual(self._log().count(sup_mod.MERGE_GIVEN_UP_LINE), 1)
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))
        self.assertNotIn(TID, self.sup._merge_deferred)
        self._restart()
        self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], self.GIVEN_UP)

    def test_a_replayed_record_gives_up_once(self):
        # R5-4: the record is replayed after the give-up (its merge writes
        # another skip note of the same generation).
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        detail = 'PR_BRANCH_CHANGED: PR 12 matches an earlier branch record'
        posted = self._settle(detail)
        orchestration._append(
            str(self.log_file), '|META|pr-auto-merge|skip|' + detail,
            note=sup_mod._control_lines.MERGE_ATTEMPT, tid=TID, generation=1)
        posted += self._settle(detail)
        self.assertEqual(len(posted), 1)
        self.assertEqual(self._log().count(sup_mod.MERGE_GIVEN_UP_LINE), 1)
        # A restart still finds the mark behind the replay's skip note.
        self._restart()
        self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))
        # A replay in a new process (the mark not in memory) neither.
        self._restart()
        self.sup._merge_deferred_rebuilt = True
        posted = self._settle(detail)
        self.assertEqual(posted, [])
        self.assertEqual(self._log().count(sup_mod.MERGE_GIVEN_UP_LINE), 1)
        self.assertEqual(self.sup._merge_given_up[TID]['pair'],
                         ('acme/web', 12))

    def test_not_this_tickets_pull_request_freezes_no_pair(self):
        # R5-5: fleetd refused the pull request the log names as not this
        # ticket's (or found it closed): no pair, no "merge acme/web#12".
        for code, words in (
                ('INTEGRATION_PR_GUARD', 'not one fleetd may merge'),
                ('PR_HEAD_MISMATCH', 'not one fleetd may merge'),
                ('PR_BASE_MISMATCH', 'not one fleetd may merge'),
                ('PR_UNKNOWN', 'not one fleetd may merge'),
                ('PR_MERGED_EARLIER', 'not one fleetd may merge'),
                ('PR_NUMBER_INVALID', 'not one fleetd may merge'),
                ('PR_CLOSED', 'reopen and merge it if it is the ticket'),
                ('PR_NOT_OPEN', 'reopen and merge it if it is the ticket')):
            with self.subTest(code=code):
                self.facts.lines.clear()
                self.sup._merge_given_up.clear()
                self._ticket(case='one-repo')
                with open(self.log_file, 'a') as fh:
                    fh.write(self._deferral_line())
                posted = self._settle(f'{code}: PR 12 is not it')
                self.assertEqual(len(posted), 1)
                text = posted[0][1]
                self.assertIn(code, text)
                self.assertIn(words, text)
                self.assertNotIn('merge acme/web#12', text)
                self.assertNotIn('acme/web#12', text)
                # R6-1, R6-5: the step that releases the dependents.
                self.assertIn(f'merge-poll.sh --observe {TID} OWNER/REPO '
                              f'NUMBER ', text)
                self.assertNotIn('manual-merge', text)
                self.assertIsNone(self.sup._merge_given_up[TID]['pair'])
                self.assertNotIn('pr_repo', self._merge_notes()[-2])
                self.assertEqual(self._merge_notes()[-2].get('code'), code)
                env = self.sup._merge_poll_control_env(
                    self.state_dir / 'runs.jsonl')
                self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], '')

    def test_the_real_detail_of_a_policy_skip_names_its_code(self):
        # R6-2: run_auto_merge's NOT_ELIGIBLE and MERGE_AUTHORIZATION
        # details carry no code prefix; the result's code does.
        for name, edit, code in (
                ('outcome', lambda: self._ticket(outcome='Rough',
                                                 case='one-repo'),
                 'NOT_ELIGIBLE'),
                ('merge policy', lambda: self.env_file.write_text(
                    self.env_file.read_text().replace(
                        'MERGE_POLICY=""', 'MERGE_POLICY="human"')),
                 'MERGE_AUTHORIZATION')):
            with self.subTest(case=name):
                self.facts.lines.clear()
                self.sup._merge_given_up.clear()
                self._ticket(case='one-repo')
                edit()
                with open(self.log_file, 'a') as fh:
                    fh.write(self._deferral_line())
                self._reap()
                skip = [line for line in self._log().splitlines()
                        if '|pr-auto-merge|skip|' in line]
                self.assertIn(f'|skip|{code}: ', skip[-1])
                posted = []
                with mock.patch.object(self.sup, '_notify_control',
                                       side_effect=lambda t, x, p=posted:
                                       p.append((t, x))):
                    self.sup._merge_deferred_pass(now=time.time())
                self.assertEqual(len(posted), 1)
                self.assertIn(f'({code})', posted[0][1])
                self.assertNotIn('UNLISTED', posted[0][1])
        self.assertEqual(sup_mod._merge_answer_code(
            orchestration.SKIPPED, 'autonomy=manual', 'NOT_ELIGIBLE'),
            'NOT_ELIGIBLE')

    def test_a_lost_notice_is_sent_after_a_restart(self):
        # R6-6: a restart between the settled give-up and the pass that
        # tells the person: the rebuild finds no notice note and tells.
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        self.facts.settled_code = 'PR_BRANCH_CHANGED'
        self._reap()
        self._restart()
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
            # Told once: a second pass and a second restart send nothing.
            self.sup._merge_deferred_pass(now=time.time())
            self._restart()
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(len(posted), 1)
        self.assertIn('(PR_BRANCH_CHANGED)', posted[0][1])
        self.assertIn('merge acme/web#12', posted[0][1])
        self.assertEqual(
            self._log().count(sup_mod.MERGE_GIVEN_UP_TOLD_LINE), 1)
        # A replayed record of a told give-up sends nothing either; of an
        # untold one (its notice note lost) it sends the notice.
        detail = 'PR_BRANCH_CHANGED: PR 12 matches an earlier branch record'
        self._restart()
        self.sup._merge_deferred_rebuilt = True
        self.assertEqual(self._settle(detail), [])
        self.facts.lines[TID] = [
            e for e in self.facts.lines[TID]
            if not e['line'].startswith(sup_mod.MERGE_GIVEN_UP_TOLD_LINE)]
        self._restart()
        self.sup._merge_deferred_rebuilt = True
        posted = self._settle(detail)
        self.assertEqual(len(posted), 1)
        self.assertEqual(self._log().count(sup_mod.MERGE_GIVEN_UP_LINE), 1)

    def test_a_notice_the_notifier_did_not_send_is_not_marked_told(self):
        # R7-1: the notifier did not run (no script, OSError, timeout):
        # no `told` mark and no told note. The next pass tries again, at
        # most MERGE_NOTICE_TRIES times with one stderr line at the end;
        # then a restart's rebuild sends it.
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        self.facts.settled_code = 'PR_BRANCH_CHANGED'
        self._reap()
        tried = []
        err = io.StringIO()
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: (tried.append(t), False)[1]), \
                contextlib.redirect_stderr(err):
            for _ in range(sup_mod.MERGE_NOTICE_TRIES + 2):
                self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(len(tried), sup_mod.MERGE_NOTICE_TRIES)
        self.assertEqual(err.getvalue().count('give-up notice not sent'), 1)
        self.assertFalse(self.sup._merge_given_up[TID]['told'])
        self.assertEqual(
            self._log().count(sup_mod.MERGE_GIVEN_UP_TOLD_LINE), 0)
        self._restart()
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(len(posted), 1)
        self.assertEqual(
            self._log().count(sup_mod.MERGE_GIVEN_UP_TOLD_LINE), 1)

    def test_a_notice_not_sent_once_is_sent_at_the_next_pass(self):
        # R7-1: one failed send leaves the notice waiting; the next pass
        # sends it and writes the told note.
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        self.facts.settled_code = 'PR_BRANCH_CHANGED'
        self._reap()
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: False):
            self.sup._merge_deferred_pass(now=time.time())
        self.assertIn(TID, self.sup._merge_given_up_notices)
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(len(posted), 1)
        self.assertTrue(self.sup._merge_given_up[TID]['told'])
        self.assertEqual(
            self._log().count(sup_mod.MERGE_GIVEN_UP_TOLD_LINE), 1)

    _OUTCOME_LINE = '2026-09-30T00:00:00Z|META|outcome|info|completed: STEP_6\n'

    def test_no_offset_skips_an_earlier_runs_deferral_on_review_not_ok(self):
        # R7-2, R8-1: an adopted worker or an older fleetd's record has no
        # `log_line_offset`; only the lines after the log's last
        # `META|outcome` line are read. An earlier run's deferral line
        # before it never makes a failed review a "merge it" notice.
        self.log_file.write_text(self._deferral_line() + self._OUTCOME_LINE
                                 + self._log())
        posted = self._settle('PR_REVIEW_NOT_OK: latest PR review terminal '
                              'is fail|FAIL')
        self.assertEqual(posted, [])
        self.assertNotIn(TID, self.sup._merge_given_up)
        self.assertNotIn(sup_mod.MERGE_GIVEN_UP_LINE, self._log())
        # Another code reads the same lines: nothing given up either.
        posted = self._settle('PR_BRANCH_CHANGED: PR 12 matches an earlier '
                              'branch record')
        self.assertEqual(posted, [])

    def test_no_offset_gives_up_once_on_this_runs_deferral(self):
        # R8-1: no offset, and the deferral line is this run's (after the
        # last `META|outcome` line): PR_REVIEW_NOT_OK gives up once, with
        # one notice carrying the check-the-review advice, never a silent
        # wait in Review.
        self.log_file.write_text(self._deferral_line() + self._OUTCOME_LINE
                                 + self._log() + self._deferral_line())
        posted = self._settle('PR_REVIEW_NOT_OK: PR review route is not OK '
                              'from a parsed PHASE_RESULT (no-bracket)')
        posted += self._settle('PR_REVIEW_NOT_OK: PR review route is not OK '
                               'from a parsed PHASE_RESULT (no-bracket)')
        self.assertEqual(len(posted), 1)
        self.assertIn('(PR_REVIEW_NOT_OK)', posted[0][1])
        self.assertIn('check the review before merging', posted[0][1])
        self.assertIn(TID, self.sup._merge_given_up)
        self.assertEqual(self._log().count(sup_mod.MERGE_GIVEN_UP_LINE), 1)

    def test_the_offset_and_the_slice_split_lines_alike(self):
        # R7 nit: a line with a character `str.splitlines` splits on (and
        # the line count does not) must not move the slice: the earlier
        # run's deferral line stays before fleetd's position.
        self.log_file.write_text('2026-10-01T00:00:00Z|META|title|info|a'
                                 '\u2028b\n' + self._deferral_line())
        offset = sup_mod._count_log_lines(str(self.log_file))
        self.assertEqual(offset, 2)
        self.assertFalse(self.sup._merge_worker_deferred(
            str(self.log_file), offset))
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        self.assertTrue(self.sup._merge_worker_deferred(
            str(self.log_file), offset))

    def test_a_give_up_line_not_written_gives_up_once(self):
        # R6 nit: `_append` False leaves the mark with no note; a replay in
        # the same fleetd gives nothing up again.
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        detail = 'PR_BRANCH_CHANGED: PR 12 matches an earlier branch record'
        real = orchestration._append

        def _append(log_file, suffix, *a, **k):
            if sup_mod.MERGE_GIVEN_UP_LINE in suffix:
                return False
            return real(log_file, suffix, *a, **k)
        with mock.patch.object(sup_mod._orchestration_mod, '_append',
                               side_effect=_append):
            posted = self._settle(detail) + self._settle(detail)
        self.assertEqual(len(posted), 1)
        self.assertIn(TID, self.sup._merge_given_up)

    def test_the_notice_carries_a_listed_code_only(self):
        # R5-6: a worker-chosen text in the answer stays in the log line.
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        posted = self._settle('PR_BRANCH_CHANGED: PR 12 <!channel> '
                              'https://evil.example')
        self.assertIn('(PR_BRANCH_CHANGED)', posted[0][1])
        self.assertNotIn('<!channel>', posted[0][1])
        self.assertNotIn('evil.example', posted[0][1])
        self.assertIn('<!channel>', self._log())
        self.facts.lines.clear()
        self.sup._merge_given_up.clear()
        self._ticket(case='one-repo')
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        posted = self._settle('<!channel>: whatever')
        self.assertIn('(UNLISTED)', posted[0][1])
        self.assertNotIn('<!channel>', posted[0][1])
        self.facts.lines.clear()
        self.sup._merge_given_up.clear()
        self._ticket(case='one-repo')
        with open(self.log_file, 'a') as fh:
            fh.write(self._deferral_line())
        posted = self._settle('gh pr merge 12 <!here> failed',
                              status=orchestration.FAILED)
        self.assertIn('(MERGE_CALL_FAILED)', posted[0][1])
        self.assertNotIn('<!here>', posted[0][1])
        self.assertEqual(sup_mod._merge_answer_code(
            orchestration.SKIPPED, 'PR_UNVERIFIED: x'), 'PR_UNVERIFIED')

    def test_a_give_up_is_watched_for_fourteen_days(self):
        # R5 nit: the given-up pair is not read from GitHub for good.
        self._reap()
        self._age_out()
        mark = self.sup._merge_given_up[TID]
        mark['at'] -= sup_mod.MERGE_GIVEN_UP_WATCH_S - 3600
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], self.GIVEN_UP)
        mark['at'] -= 7200
        env = self.sup._merge_poll_control_env(self.state_dir / 'runs.jsonl')
        self.assertEqual(env['MERGE_POLL_CONTROL_GIVEN_UP'], '')
        self.assertNotIn(TID, self.sup._merge_given_up)
        # The rebuilt mark ages from its note's time.
        note = [n for n in self._merge_notes()
                if n['line'].startswith(sup_mod.MERGE_GIVEN_UP_LINE)][-1]
        note['at'] = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(
            time.time() - sup_mod.MERGE_GIVEN_UP_WATCH_S - 3600))
        self._restart()
        self.sup._merge_deferred_pass(now=time.time())
        self.assertNotIn(TID, self.sup._merge_given_up)

    def test_a_ticket_busy_for_good_gives_up_at_the_ceiling(self):
        # R4-8: queued (or a record open) for 7 days: given up anyway.
        self.assertEqual(sup_mod.MERGE_DEFER_CEILING_S,
                         post_dispatch.MAX_AGE_S)
        self._reap()
        with mock.patch.object(self.sup, '_merge_deferred_busy_locked',
                               return_value='the ticket has a queue entry'):
            posted = self._age_out(by=sup_mod.MERGE_DEFER_CEILING_S - 3600)
            self.assertEqual(posted, [])
            posted = self._age_out(by=3600)
        self.assertEqual(len(posted), 1)
        self.assertIn('168h', posted[0][1])
        self.assertIn(TID, self.sup._merge_given_up)
        self.assertIn('the ticket still waits: the ticket has a queue entry',
                      self._log())

    def test_a_running_worker_is_the_busy_answer_that_ages(self):
        with mock.patch.object(self.sup._children, 'get',
                               return_value={'pid': 1}):
            self.assertIs(self.sup._merge_deferred_busy_locked(TID),
                          self.sup.MERGE_DEFER_WORKER_BUSY)

    def test_a_queued_ticket_does_not_age_out(self):
        self._reap()
        self.sup._merge_deferred[TID]['first'] -= (
            sup_mod.MERGE_DEFER_MAX_AGE_S)
        posted = []
        for busy in ('the ticket has a queue entry',
                     'post-dispatch work is in flight',
                     'a post-dispatch record is open'):
            with self.subTest(busy=busy), \
                    mock.patch.object(self.sup, '_merge_deferred_busy_locked',
                                      return_value=busy), \
                    mock.patch.object(self.sup, '_notify_control',
                                      lambda t, x: posted.append((t, x)) or True):
                self.sup._merge_deferred_pass(now=self._later(1))
                self.assertIn(TID, self.sup._merge_deferred)
        self.assertEqual(posted, [])
        self.assertNotIn(TID, self.sup._merge_given_up)

    def test_a_fault_before_the_first_read_sweeps_by_todays_rule(self):
        seen = []
        lib = Path(self.root / 'lib')
        lib.mkdir()
        (lib / 'merge-poll.sh').write_text('')
        env = mock.patch.dict(os.environ, {
            sup_mod.CONTROL_FACTS_DIR_SETTING: str(self.root / 'facts'),
            'MERGE_POLL_CONTROL_PRS': 'leftover'})
        env.start()
        self.addCleanup(env.stop)
        with mock.patch.object(sup_mod._phase_mod, 'ticket_auto_lib_dir',
                               return_value=str(lib)), \
                mock.patch.object(sup_mod._helper, 'run_helper',
                                  side_effect=lambda *a, **k:
                                  seen.append(k['env'])):
            self.facts.faulted_unread = lambda: True
            self.sup._merge_poll_sweep()
            self.facts.faulted_unread = lambda: False
            self.sup._merge_poll_sweep()
        self.assertNotIn(sup_mod.CONTROL_FACTS_DIR_SETTING, seen[0])
        for name in sup_mod.MERGE_POLL_CONTROL_SETTINGS:
            self.assertNotIn(name, seen[0])
        self.assertIn(sup_mod.CONTROL_FACTS_DIR_SETTING, seen[1])
        self.assertIn('MERGE_POLL_CONTROL_FILE', seen[1])
        self.assertIn('MERGE_POLL_CONTROL_GIVEN_UP', seen[1])

# ── slice 6b-B2: a directive hold defers the merge ──────────────────────────

class DirectiveDeferredMergeTest(_Base):
    """A STEP_4_6 merge skipped with DIRECTIVE_CHANGED (the epic's Branch
    Directive changed to a looser one, waiting for a person) is a deferral
    like PR_UNVERIFIED: never slice 5's give-up as if the merge had failed,
    no ageing while a person pause holds the ticket, and the merge is tried
    again once the change is settled."""

    PENDING = ('EP-4', 5, 'a' * 64)
    PAIR = DeferredMergeTest.PAIR
    MERGE = DeferredMergeTest.MERGE
    _later = DeferredMergeTest._later
    _merge_notes = DeferredMergeTest._merge_notes
    _restart = DeferredMergeTest._restart

    def setUp(self):
        super().setUp()
        self.facts = _Facts()
        self.sup._facts = self.facts
        sup_mod._control_lines.install(
            lambda tid, kind, line, extra: self.facts.line_written(
                tid, kind, line, extra),
            lambda tid, kind: self.facts.line_notes(tid, kind))
        self.addCleanup(sup_mod._control_lines.uninstall)
        env = mock.patch.dict(os.environ, {
            'FLEET_PIPELINE_LOG_DIR': str(self.tickets / 'logs')})
        env.start()
        self.addCleanup(env.stop)
        self._ticket(case='one-repo')
        self.pr_json.write_text(json.dumps(
            {'headRefName': 'feat', 'state': 'OPEN', 'baseRefName': 'main',
             'isCrossRepository': False, 'comments': []}))
        self.pending = self.PENDING
        self.facts.directive_merge_pending = lambda tid: self.pending
        self.facts.verified.add(self.PAIR)

    def _worker_deferred(self):
        with open(self.log_file, 'a') as fh:
            fh.write('2026-10-01T00:00:01Z|META|uat-decision|info|Review; '
                     'merge deferred to fleetd: auto-merge\n')

    def test_a_directive_skip_is_deferred_not_given_up(self):
        # The worker left the merge to fleetd: any other first skip would
        # give the merge up here (R4-2). DIRECTIVE_CHANGED waits instead.
        self._worker_deferred()
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self._reap()
            self.sup._merge_deferred_pass(now=time.time())
        self.assertEqual(self._gh_calls('pr merge'), [])
        log = self._log()
        self.assertIn('|META|pr-auto-merge|skip|DIRECTIVE_CHANGED: epic '
                      "EP-4's Branch Directive changed (episode 5)", log)
        self.assertIn("|META|pr-auto-merge|info|deferred: the epic's Branch "
                      'Directive change waits for a person', log)
        self.assertNotIn('left for a person', log)
        self.assertIn(TID, self.sup._merge_deferred)
        self.assertNotIn(TID, self.sup._merge_given_up)
        self.assertEqual(posted, [])

    def test_a_person_pause_stops_the_age_and_the_release_merges(self):
        self._reap()
        entry = self.sup._merge_deferred[TID]
        entry['first'] -= 2 * sup_mod.MERGE_DEFER_CEILING_S
        with mock.patch.object(self.sup, '_merge_deferred_person_held_locked',
                               return_value='DIRECTIVE_CHANGED'), \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'run_auto_merge') as merge:
            for _ in range(3):
                self.sup._merge_deferred_pass(now=self._later(1) + 10 ** 7)
        merge.assert_not_called()
        self.assertIn(TID, self.sup._merge_deferred)
        self.assertNotIn('left for a person', self._log())
        # The person confirms (or the tracker is put back): the wait starts
        # again and the next try merges.
        self.pending = None
        now = self._later(1) + 10 ** 7
        self.sup._merge_deferred_pass(now=now)
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])
        self.assertNotIn(TID, self.sup._merge_deferred)

    def test_a_retry_that_still_waits_backs_off_and_writes_nothing(self):
        self._reap()
        lines = self._log().count('|META|pr-auto-merge|')
        now = self._later(1)
        self.sup._merge_deferred_pass(now=now)
        entry = self.sup._merge_deferred[TID]
        self.assertEqual(entry['delay'], 2 * sup_mod.MERGE_DEFER_FIRST_S)
        self.assertTrue(entry['last'].startswith('DIRECTIVE_CHANGED: '))
        self.assertEqual(self._log().count('|META|pr-auto-merge|'), lines)
        self.assertEqual(self._gh_calls('pr merge'), [])

    def _aged(self, pending, restart=False):
        """Reap, one retry (`last` = DIRECTIVE_CHANGED), optionally a
        restart, then the entry past MERGE_DEFER_MAX_AGE_S with the change
        `pending` (None: settled); one more pass. Returns the notices."""
        self._reap()
        self.sup._merge_deferred_pass(now=self._later(1))
        if restart:
            (self.root / 'scratch' / f'ticket-auto-{TID}-env.sh').write_text(
                self.env_file.read_text())
            self._restart()
            self.facts.directive_merge_pending = lambda tid: self.pending
            self.facts.verified.add(self.PAIR)
            with mock.patch.object(self.sup, '_merge_deferred_try'):
                self.sup._merge_deferred_pass(now=time.time())
        entry = self.sup._merge_deferred[TID]
        now = max(entry['next'], time.time()) + 1
        entry['first'] = now - sup_mod.MERGE_DEFER_MAX_AGE_S - 60
        entry['next'] = now
        self.pending = pending
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(now=now)
        return posted

    def test_b2_m1_still_pending_at_the_maximum_age_never_gives_up(self):
        # Review of 6b-B2 (B2-M1): no pause stops the age (the hold store
        # did not start) and the change is still pending at 24 h. fleetd
        # keeps deferring and tells the confirm step once, never a merge.
        posted = self._aged(self.PENDING)
        self.assertIn(TID, self.sup._merge_deferred)
        self.assertNotIn(TID, self.sup._merge_given_up)
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertNotIn('left for a person', self._log())
        (notice,) = posted
        self.assertIn('fleet-directive-confirm.sh EP-4', notice[1])
        self.assertIn('DIRECTIVE_CHANGED', notice[1])
        self.assertNotIn('merge-poll', notice[1])
        self.assertNotIn('merge it', notice[1].lower())
        self.assertNotIn('merge ', notice[1].replace('the merge ', ''))
        self.assertNotIn('never verified', notice[1])
        # A second pass at the next due time tells nothing again.
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            self.sup._merge_deferred_pass(
                now=self._later(sup_mod.MERGE_DEFER_MAX_AGE_S + 1))
        self.assertEqual(posted, [])
        self.assertIn(TID, self.sup._merge_deferred)
        # Settled later: the next try merges.
        self.pending = None
        self.sup._merge_deferred_pass(now=self._later(1))
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])

    def test_cnit_one_directive_notice_per_epic_and_episode(self):
        # Review of 6b-C (nit): an epic with 20 deferred children sends one
        # 24 h notice per episode, not one per child.
        posted = []
        with mock.patch.object(self.sup, '_notify_control',
                               lambda t, x: posted.append((t, x)) or True):
            sent = [self.sup._merge_directive_tell(f'EP-{n}', {},
                                                   self.PENDING)
                    for n in range(10, 30)]
            self.assertEqual(sent, [True] + [False] * 19)
            # A new episode of the epic is told again, once.
            later = ('EP-4', 6, 'b' * 64)
            sent = [self.sup._merge_directive_tell(f'EP-{n}', {}, later)
                    for n in range(10, 13)]
            self.assertEqual(sent, [True, False, False])
        self.assertEqual(len(posted), 2)

    def test_b2_m1_settled_at_the_maximum_age_merges_now(self):
        posted = self._aged(None)
        self.assertEqual(posted, [])
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])
        self.assertNotIn('left for a person', self._log())

    def test_b2_s5_settled_after_a_restart_merges_on_the_next_try(self):
        # The deferral's age is rebuilt from the notes (it includes the
        # held time); its last answer is rebuilt too, so the change is
        # asked again instead of a give-up.
        posted = self._aged(None, restart=True)
        self.assertEqual(posted, [])
        self.assertEqual(self._gh_calls('pr merge'), [self.MERGE])
        self.assertNotIn('left for a person', self._log())

    def test_b2_s5_still_pending_after_a_restart_never_gives_up(self):
        posted = self._aged(self.PENDING, restart=True)
        self.assertIn(TID, self.sup._merge_deferred)
        self.assertEqual(self._gh_calls('pr merge'), [])
        self.assertNotIn('left for a person', self._log())
        (notice,) = posted
        self.assertIn('fleet-directive-confirm.sh EP-4', notice[1])

    def test_a_restart_rebuilds_a_directive_deferral(self):
        self._reap()
        notes = self._merge_notes()
        self.assertTrue(notes[-2]['line'].startswith(
            'META|pr-auto-merge|skip|DIRECTIVE_CHANGED: '), notes)
        self.assertTrue(sup_mod._merge_defer_note_is_deferral(notes[-2]))
        self.assertTrue(sup_mod._merge_defer_note_is_deferral(
            {'line': 'META|pr-auto-merge|skip|DIRECTIVE_CHANGED: x'}))
        self.assertFalse(sup_mod._merge_defer_note_is_deferral(
            {'line': 'META|pr-auto-merge|skip|PR_UNKNOWN: x'}))
        (self.root / 'scratch' / f'ticket-auto-{TID}-env.sh').write_text(
            self.env_file.read_text())
        self._restart()
        self.facts.directive_merge_pending = lambda tid: self.pending
        with mock.patch.object(self.sup, '_merge_deferred_try'):
            self.sup._merge_deferred_pass(now=time.time())
        self.assertIn(TID, self.sup._merge_deferred)

    def test_the_notice_codes_name_the_directive(self):
        self.assertIn('DIRECTIVE_CHANGED', sup_mod.MERGE_NOTICE_CODES)
        self.assertEqual(sup_mod._merge_answer_code(
            sup_mod._orchestration_mod.SKIPPED, 'DIRECTIVE_CHANGED: x'),
            'DIRECTIVE_CHANGED')


# ── carried from PR 1's review: a narrower environment per item ─────────────

class ItemEnvironmentTest(_Base):

    def test_the_merge_and_the_check_see_github_and_never_the_tracker(self):
        self._ticket()
        self._reap()
        self.assertTrue(self._gh_calls('pr merge'))
        self.assertEqual(set(self.seen.read_text().split()), {'github'})

    def test_a_local_script_sees_neither_credential(self):
        seen = self.root / 'bash.seen'
        lib = self.root / 'lib'
        lib.mkdir()
        (lib / 'peek.sh').write_text(
            '#!/usr/bin/env bash\n'
            f'echo "${{LINEAR_API_KEY:-none}} '
            f'${{GITHUB_PERSONAL_ACCESS_TOKEN:-none}}" > "{seen}"\n')
        ctx = self.sup._post_dispatch_ctx(
            TID, {'log_file': str(self.log_file), 'env_file': ''})
        orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'peek.sh'}, ctx, lib_dir=lib)
        self.assertEqual(seen.read_text().split(), ['none', 'none'])

    def test_the_trigger_gets_the_tracker_group_only(self):
        ctx = self.sup._post_dispatch_ctx(
            TID, {'log_file': str(self.log_file), 'env_file': ''})
        env = orchestration._item_env(
            ctx, {'kind': 'flow_trigger', 'trigger': 'implement-complete'})
        self.assertEqual(env.get('LINEAR_API_KEY'), 'not-a-real-key')
        self.assertNotIn('GITHUB_PERSONAL_ACCESS_TOKEN', env)


if __name__ == '__main__':
    unittest.main()
