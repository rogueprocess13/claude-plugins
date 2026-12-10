"""The between-phase item runner (phase-dispatch-complete, slice 2).

Design D2 (placeholders, `tid_first`, an explicit environment), D4
(`flow.sh` through `flow-run.sh`, fenced by the reaped worker's generation)
and D14 (a script entry that is not there is a visible stop).

The flow tests run this checkout's real `flow-run.sh` and `flow.sh` against a
scratch `REPOS_ROOT`; `_hermetic` keeps them off any installed copy.
"""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

os.environ.setdefault('FLEET_STARTUP_ENV_CHECK', 'false')

from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import router_step  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TICKET_AUTO_LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
TABLE_PATH = (REPO_ROOT / 'ticket-auto-pipeline' / 'skills' / 'ticket-flow'
              / 'dispatch-table.json')
TID = 'TST-1'

_ARGS_STUB = '''#!/usr/bin/env bash
printf '%s\\n' "$#" "$@" > "$(dirname "$0")/args.out"
'''


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


def _item(table, step_id, when, script):
    for item in orchestration.orchestration_items(table, step_id, when):
        if item.get('script') == script:
            return item
    raise AssertionError(f'{script} not declared at {step_id} {when}')


class _Tmp(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.lib = self.root / 'lib'
        self.lib.mkdir()
        self.log = self.root / f'{TID}-pipeline.log'
        self.log.write_text('')
        self.addCleanup(self._tmp.cleanup)

    def _script(self, name, body):
        path = self.lib / name
        path.write_text(body)
        return path

    def _args(self):
        lines = (self.lib / 'args.out').read_text().splitlines()
        return lines[1:1 + int(lines[0])]


class TableArgsTest(unittest.TestCase):
    """Task 2.2: the table gives the STEP_4 scripts the arguments they take."""

    def setUp(self):
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)

    def test_outcome_label_check_gets_the_log_file(self):
        item = _item(self.table, 'STEP_4', 'post_dispatch',
                     'outcome-label-check.sh')
        self.assertEqual(item['args'], ['{LOG_FILE}'])
        self.assertTrue(item.get('tid_first', True))

    def test_planned_feedback_write_is_called_through_run(self):
        item = _item(self.table, 'STEP_4', 'post_dispatch',
                     'planned-feedback-write.sh')
        self.assertEqual(item['args'], ['run', '{TICKET_ID}', '{LOG_FILE}'])
        self.assertIs(item['tid_first'], False)
        self.assertEqual(item['expects'], ['PLANNED_FEEDBACK'])

    def test_plan_review_items_do_not_put_the_ticket_first(self):
        for when in ('pre_dispatch', 'post_dispatch'):
            item = _item(self.table, 'STEP_2_2', when, 'plan-review.sh')
            self.assertIs(item['tid_first'], False)
            self.assertIn('{TICKET_ID}', item['args'])


class PlaceholderTest(_Tmp):
    """Task 2.3: placeholders and `tid_first`."""

    def test_placeholders_are_filled_and_the_ticket_comes_first(self):
        self._script('a.sh', _ARGS_STUB)
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'a.sh',
             'args': ['--log-file', '{LOG_FILE}', 'x={TICKET_ID}']},
            {'tid': TID, 'LOG_FILE': str(self.log)}, lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.OK)
        self.assertEqual(self._args(), [TID, '--log-file', str(self.log),
                                        f'x={TID}'])

    def test_tid_first_false_leaves_the_ticket_to_the_arguments(self):
        self._script('a.sh', _ARGS_STUB)
        orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'a.sh', 'tid_first': False,
             'args': ['run', '{TICKET_ID}', '{LOG_FILE}']},
            {'tid': TID, 'LOG_FILE': str(self.log)}, lib_dir=self.lib)
        self.assertEqual(self._args(), ['run', TID, str(self.log)])

    def test_an_unknown_placeholder_fails_the_item_and_runs_nothing(self):
        self._script('a.sh', _ARGS_STUB)
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'a.sh', 'args': ['{BRANCH}']},
            {'tid': TID, 'LOG_FILE': str(self.log)}, lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertIn('{BRANCH}', result.detail)
        self.assertFalse((self.lib / 'args.out').exists())

    def test_a_placeholder_with_no_value_fails_the_item(self):
        self._script('a.sh', _ARGS_STUB)
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'a.sh', 'args': ['{LOG_FILE}']},
            {'tid': TID}, lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertFalse((self.lib / 'args.out').exists())

    def test_text_in_braces_that_is_no_name_is_left_alone(self):
        self.assertEqual(
            orchestration.substitute_args(['{}', '{1}', 'a{b c}'],
                                          {'tid': TID}),
            ['{}', '{1}', 'a{b c}'])


class ItemEnvTest(_Tmp):
    """Task 2.3: `build_item_env` is an explicit environment."""

    SOURCE = {
        'PATH': '/usr/bin:/bin', 'HOME': '/home/x',
        'REPOS_ROOT': '/from/fleetd', 'LINEAR_API_KEY': 'k',
        'GITHUB_PERSONAL_ACCESS_TOKEN': 'g',
        'FLEET_STATE_DIR': '/state', 'TICKET_TMP_DIR': '/scratch',
        'FLEET_GENERATION': '99', 'FLEET_WORKER_PID': '7',
        'SOME_OTHER_SECRET': 'no', 'AWS_SECRET_ACCESS_KEY': 'no',
    }

    def test_the_script_root_is_passed_by_name(self):
        # An item's script finds the pipeline's files in the script root
        # through this name; it does not depend on the FLEET_ prefix rule.
        self.assertIn('FLEET_SCRIPT_ROOT', orchestration._ENV_PASS)
        env = orchestration.build_item_env(
            {'tid': TID}, environ={'FLEET_SCRIPT_ROOT': '/srv/root'})
        self.assertEqual(env.get('FLEET_SCRIPT_ROOT'), '/srv/root')
        self.assertNotIn(
            'FLEET_SCRIPT_ROOT',
            orchestration.build_item_env({'tid': TID}, environ={}))

    def test_only_named_variables_are_passed(self):
        env = orchestration.build_item_env({'tid': TID}, environ=self.SOURCE)
        self.assertEqual(env['PATH'], '/usr/bin:/bin')
        self.assertEqual(env['HOME'], '/home/x')
        self.assertEqual(env['FLEET_STATE_DIR'], '/state')
        self.assertEqual(env['TICKET_TMP_DIR'], '/scratch')
        self.assertNotIn('SOME_OTHER_SECRET', env)
        self.assertNotIn('AWS_SECRET_ACCESS_KEY', env)

    def test_the_base_environment_carries_no_credential(self):
        env = orchestration.build_item_env({'tid': TID}, environ=self.SOURCE)
        self.assertNotIn('LINEAR_API_KEY', env)
        self.assertNotIn('GITHUB_PERSONAL_ACCESS_TOKEN', env)

    def _ctx(self):
        ctx = {'tid': TID}
        ctx['env'] = orchestration.build_item_env(ctx, environ=self.SOURCE)
        ctx['secret_env'] = orchestration.secret_env(environ=self.SOURCE)
        return ctx

    def test_an_item_gets_only_the_credentials_its_kind_needs(self):
        ctx = self._ctx()
        cases = (
            ({'kind': 'bash', 'script': 'x.sh'}, set()),
            ({'kind': 'flow_trigger', 'trigger': 't'}, {'LINEAR_API_KEY'}),
            ({'kind': 'auto_merge'}, {'GITHUB_PERSONAL_ACCESS_TOKEN'}),
            ({'kind': 'pr_feedback_check'},
             {'GITHUB_PERSONAL_ACCESS_TOKEN'}),
        )
        secrets = {'LINEAR_API_KEY', 'GITHUB_PERSONAL_ACCESS_TOKEN'}
        for item, want in cases:
            with self.subTest(kind=item['kind']):
                env = orchestration._item_env(ctx, item)
                self.assertEqual(secrets & set(env), want)

    def test_a_gh_item_gets_what_gh_needs_to_reach_github(self):
        # A proxy, a private CA, an enterprise host, a config dir: without
        # them `gh` fails on such a host. By name; nothing else of fleetd's.
        names = ('XDG_CONFIG_HOME', 'HTTPS_PROXY', 'HTTP_PROXY', 'NO_PROXY',
                 'SSL_CERT_FILE', 'SSL_CERT_DIR', 'GH_ENTERPRISE_TOKEN',
                 'GH_HOST')
        source = dict(self.SOURCE, **{name: f'v-{name}' for name in names})
        ctx = {'tid': TID}
        ctx['env'] = orchestration.build_item_env(ctx, environ=source)
        ctx['secret_env'] = orchestration.secret_env(environ=source)
        for kind in ('auto_merge', 'pr_feedback_check'):
            env = orchestration._item_env(ctx, {'kind': kind})
            for name in names:
                self.assertEqual(env.get(name), f'v-{name}', (kind, name))
            self.assertNotIn('SOME_OTHER_SECRET', env)
            self.assertNotIn('AWS_SECRET_ACCESS_KEY', env)
            self.assertNotIn('LINEAR_API_KEY', env)
        for item in ({'kind': 'bash', 'script': 'x.sh'},
                     {'kind': 'flow_trigger', 'trigger': 't'}):
            env = orchestration._item_env(ctx, item)
            for name in names:
                self.assertNotIn(name, env, (item['kind'], name))

    def test_an_item_may_name_its_own_groups(self):
        env = orchestration._item_env(
            self._ctx(), {'kind': 'bash', 'script': 'x.sh',
                          'secrets': ['github']})
        self.assertIn('GITHUB_PERSONAL_ACCESS_TOKEN', env)
        self.assertNotIn('LINEAR_API_KEY', env)

    def test_an_unknown_group_adds_nothing(self):
        env = orchestration._item_env(
            self._ctx(), {'kind': 'bash', 'script': 'x.sh',
                          'secrets': ['aws', 7]})
        self.assertNotIn('AWS_SECRET_ACCESS_KEY', env)
        self.assertNotIn('LINEAR_API_KEY', env)

    def test_fleetd_is_not_a_worker(self):
        env = orchestration.build_item_env({'tid': TID}, environ=self.SOURCE)
        self.assertNotIn('FLEET_GENERATION', env)
        self.assertNotIn('FLEET_WORKER_PID', env)

    def test_ctx_values_win(self):
        env = orchestration.build_item_env(
            {'tid': TID, 'REPOS_ROOT': '/from/ctx', 'LOG_FILE': '/l.log',
             'HB_LOG_FILE': '/hb.log', 'generation': 4},
            environ=self.SOURCE)
        self.assertEqual(env['REPOS_ROOT'], '/from/ctx')
        self.assertEqual(env['LOG_FILE'], '/l.log')
        self.assertEqual(env['HB_LOG_FILE'], '/hb.log')
        self.assertEqual(env['FLEET_GENERATION'], '4')

    def test_an_empty_ctx_value_unsets_the_variable(self):
        env = orchestration.build_item_env({'tid': TID, 'REPOS_ROOT': ''},
                                           environ=self.SOURCE)
        self.assertNotIn('REPOS_ROOT', env)

    def test_the_runner_uses_the_environment_ctx_carries(self):
        self._script('env.sh', '#!/usr/bin/env bash\n'
                     'echo "${PDC_MARK:-unset} ${PDC_HIDDEN:-unset}" '
                     '> "$(dirname "$0")/env.out"\n')
        with mock.patch.dict(os.environ, {'PDC_HIDDEN': 'leaked'}):
            env = orchestration.build_item_env({'tid': TID})
            env['PDC_MARK'] = 'explicit'
            orchestration.run_bash_item(
                {'kind': 'bash', 'script': 'env.sh'},
                {'tid': TID, 'env': env}, lib_dir=self.lib)
        self.assertEqual((self.lib / 'env.out').read_text().strip(),
                         'explicit unset')

    def test_no_whole_environment_copy_was_added(self):
        # Design D2: new runner code builds its environment by name. The
        # copies that exist are debt and may only go down.
        source = Path(orchestration.__file__).read_text()
        self.assertLessEqual(source.count("{**os.environ}"), 4)


class FlowTriggerTest(_Tmp):
    """Task 2.4: the real `flow-run.sh` and `flow.sh`."""

    ITEM = {'kind': 'flow_trigger', 'trigger': 'implement-complete',
            'on_failure': 'log_and_continue'}

    def setUp(self):
        super().setUp()
        self.repos = self.root / 'repos'
        self.repos.mkdir()
        self.state = self.root / 'state'
        self.state.mkdir()
        self.cwd = self.root / 'cwd'
        self.cwd.mkdir()

    def _ctx(self, repos_root=None, generation=None):
        ctx = {'tid': TID, 'LOG_FILE': str(self.log), 'cwd': str(self.cwd),
               'REPOS_ROOT': str(self.repos) if repos_root is None
               else repos_root}
        if generation is not None:
            ctx['generation'] = generation
        source = dict(os.environ)
        source['FLEET_STATE_DIR'] = str(self.state)
        source['FLEET_PIPELINE_LOG_DIR'] = str(self.root)
        ctx['env'] = orchestration.build_item_env(ctx, environ=source)
        return ctx

    def _manifests(self):
        return list(self.repos.rglob('manifest.json'))

    def test_the_trigger_goes_through_flow_run_with_the_log_file(self):
        seen = {}
        real = orchestration._run_script

        def spy(args, timeout, env, cwd=None):
            seen['args'] = list(args)
            seen['env'] = dict(env or {})
            return real(args, timeout, env, cwd=cwd)

        with mock.patch.object(orchestration, '_run_script',
                               side_effect=spy):
            result = orchestration.run_flow_trigger(
                self.ITEM, self._ctx(generation=3), lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(result.status, orchestration.OK, result)
        self.assertEqual(seen['args'][1],
                         str(TICKET_AUTO_LIB / 'flow-run.sh'))
        self.assertEqual(seen['args'][2:],
                         ['--log-file', str(self.log), TID,
                          'implement-complete', '--generation', '3'])
        self.assertEqual(seen['env']['REPOS_ROOT'], str(self.repos))
        self.assertEqual(seen['env']['FLOW_RUN_FLOW_SH'],
                         str(_hermetic.CHECKOUT_FLOW_SH))
        self.assertTrue(self._manifests())

    def test_an_unset_repos_root_is_a_visible_failed_item(self):
        result = orchestration.run_flow_trigger(
            self.ITEM, self._ctx(repos_root=''), lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertEqual(result.exit_code, 13)
        self.assertIn('13', result.detail)
        log = self.log.read_text()
        self.assertIn('|META|flow-error|fail|exit 13: implement-complete',
                      log)
        self.assertEqual(self._manifests(), [])

    def test_a_superseded_generation_is_refused_by_the_fence(self):
        (self.state / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': 5}))
        result = orchestration.run_flow_trigger(
            self.ITEM, self._ctx(generation=5), lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertEqual(result.exit_code, 10)
        self.assertEqual(self._manifests(), [])

    def test_a_newer_generation_passes_the_same_fence(self):
        (self.state / f'{TID}-fence').write_text(
            json.dumps({'fenced_generation': 5}))
        result = orchestration.run_flow_trigger(
            self.ITEM, self._ctx(generation=6), lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(result.status, orchestration.OK, result)

    def test_an_unknown_trigger_is_unavailable(self):
        result = orchestration.run_flow_trigger(
            {'kind': 'flow_trigger', 'trigger': 'no-such-trigger'},
            self._ctx(), lib_dir=TICKET_AUTO_LIB)
        self.assertEqual(result.status, orchestration.UNAVAILABLE)
        self.assertEqual(result.exit_code, 3)

    def test_a_lib_without_flow_run_is_unavailable(self):
        result = orchestration.run_flow_trigger(
            self.ITEM, self._ctx(), lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.UNAVAILABLE)
        self.assertTrue(result.blocking)

    def test_a_wrapper_that_prints_no_result_is_unavailable(self):
        self._script('flow-run.sh', '#!/usr/bin/env bash\nexit 0\n')
        result = orchestration.run_flow_trigger(
            self.ITEM, self._ctx(), lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.UNAVAILABLE)


class MixedVersionTest(_Tmp):
    """Task 2.5: an old-shaped script ends in ROUTER_STEP_UNAVAILABLE."""

    def setUp(self):
        super().setUp()
        self.table = phase_mod.DispatchTable.load(TABLE_PATH)
        self.ctx = {'tid': TID, 'LOG_FILE': str(self.log)}

    def test_a_sourced_only_script_prints_no_result_keys(self):
        # planned-feedback-write.sh before it had `run`: functions only.
        self._script('planned-feedback-write.sh',
                     'planned_feedback_write() { return 0; }\n')
        item = _item(self.table, 'STEP_4', 'post_dispatch',
                     'planned-feedback-write.sh')
        result = orchestration.run_bash_item(item, self.ctx,
                                             lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.UNAVAILABLE)
        self.assertTrue(result.blocking)
        self.assertIn('PLANNED_FEEDBACK', result.detail)

    def test_a_script_that_answers_with_usage(self):
        self._script('old.sh', '#!/usr/bin/env bash\n'
                     'echo "Usage: old.sh <TICKET-ID>" >&2\nexit 1\n')
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'old.sh', 'blocking': False},
            self.ctx, lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.UNAVAILABLE)
        self.assertEqual(result.exit_code, 1)

    def test_a_script_that_does_not_know_the_subcommand(self):
        self._script('old.sh', '#!/usr/bin/env bash\n'
                     'echo "old.sh: unknown subcommand: run" >&2\nexit 2\n')
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'old.sh'}, self.ctx, lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.UNAVAILABLE)

    def test_usage_words_on_stdout_are_a_result_not_a_missing_entry(self):
        # A script's stdout carries its results, which may quote ticket
        # text. Only its stderr says anything about its own interface.
        self._script('recount.sh', '#!/usr/bin/env bash\n'
                     'echo "UNCHECKED_ITEMS=- [ ] reject an unknown option"'
                     '\nexit 1\n')
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'recount.sh', 'blocking': False},
            self.ctx, lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.FAILED)

    def test_an_ordinary_failure_is_not_unavailable(self):
        self._script('gate.sh', '#!/usr/bin/env bash\n'
                     'echo "REASON=incomplete"\nexit 1\n')
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'gate.sh'}, self.ctx, lib_dir=self.lib)
        self.assertEqual(result.status, orchestration.FAILED)

    def test_the_sequence_stops_and_the_log_says_why(self):
        self._script('old.sh', '#!/usr/bin/env bash\n'
                     'echo "Usage: old.sh" >&2\nexit 1\n')
        self._script('after.sh', _ARGS_STUB)
        results = orchestration._run_items(
            [{'kind': 'bash', 'script': 'old.sh', 'blocking': False},
             {'kind': 'bash', 'script': 'after.sh'}],
            self.ctx, lib_dir=self.lib)
        self.assertEqual([r.status for r in results],
                         [orchestration.UNAVAILABLE])
        self.assertFalse((self.lib / 'args.out').exists())
        self.assertIs(orchestration.unavailable_result(results), results[0])
        self.assertRegex(
            self.log.read_text(),
            r'\|META\|router-step\|fail\|ROUTER_STEP_UNAVAILABLE — old\.sh: ')

    def test_the_current_scripts_answer_the_table_s_calls(self):
        # The other side of the same rule: this checkout's own scripts, as
        # the table calls them, are never read as unavailable.
        repos = self.root / 'repos'
        repos.mkdir()
        self.log.write_text(
            '2026-01-01T00:00:00Z|IMPLEMENT|implement|done|ok\n')
        ctx = dict(self.ctx, REPOS_ROOT=str(repos), cwd=str(self.root))
        source = dict(os.environ, FROM_PLANNED='false')
        source.pop('REPOS_ROOT', None)
        ctx['env'] = orchestration.build_item_env(ctx, environ=source)
        for script in ('outcome-label-check.sh',
                       'planned-feedback-write.sh'):
            item = _item(self.table, 'STEP_4', 'post_dispatch', script)
            with self.subTest(script=script):
                result = orchestration.run_bash_item(
                    item, ctx, lib_dir=TICKET_AUTO_LIB)
                self.assertNotEqual(result.status, orchestration.UNAVAILABLE,
                                    result)
                self.assertIsNotNone(result.exit_code)


class UnavailableStopsTheStepTest(_Tmp):
    """The one path that runs declared items today (the gate's pre_dispatch)
    ends in the gate-stop, not in the gate."""

    def test_bash_step_with_an_unavailable_item_is_a_terminal(self):
        state = self.root / 'state'
        state.mkdir()
        sup = sup_mod.Supervisor(state_dir=str(state),
                                 pidfile=str(state / 'test.pid'))
        table = phase_mod.DispatchTable.load(TABLE_PATH)
        missing = orchestration.StepResult(
            'bash', orchestration.UNAVAILABLE,
            'plan-commit.sh: answered with usage', True, 1)
        with mock.patch.object(sup, '_run_pre_dispatch_locked',
                               return_value=[missing]), \
                mock.patch.object(phase_mod, 'run_gate_check') as gate, \
                mock.patch.object(sup_mod._orchestration_mod,
                                  'finalize_terminal') as finalize, \
                mock.patch.object(sup_mod, '_notify_gate_stop'), \
                mock.patch.object(sup, 'spawn_phase') as spawn_phase:
            sup._dispatch_step_locked(TID, 'STEP_2_5', table, str(self.log),
                                      '', '', 'dispatched')
        gate.assert_not_called()
        spawn_phase.assert_not_called()
        self.assertEqual(
            finalize.call_args[0][3],
            orchestration.GATE_STOP_ROUTER_STEP_UNAVAILABLE)




class ProcessGroupKillTest(unittest.TestCase):
    """An item that outlives its timeout takes its children with it: the
    item runs in its own session and the whole group is killed."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.lib = self.root / 'lib'
        self.lib.mkdir()
        self.pid_file = self.root / 'child.pid'

    def _alive(self, pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        # A killed, not yet reaped child of init still answers kill -0.
        try:
            state = Path(f'/proc/{pid}/stat').read_text().split()[2]
        except OSError:
            return False
        return state != 'Z'

    def _child_gone(self):
        import time
        pid = int(self.pid_file.read_text().strip())
        for _ in range(50):
            if not self._alive(pid):
                return True
            time.sleep(0.1)
        os.kill(pid, 9)
        return False

    def _slow(self, name):
        script = self.lib / name
        script.write_text(
            '#!/usr/bin/env bash\n'
            f'sleep 60 &\necho $! > {self.pid_file}\nwait\n')
        return script

    def test_a_bash_item_s_child_does_not_outlive_the_timeout(self):
        self._slow('slow.sh')
        result = orchestration.run_bash_item(
            {'kind': 'bash', 'script': 'slow.sh', 'blocking': False},
            {'tid': TID, 'env': {'PATH': os.environ['PATH']}},
            lib_dir=self.lib, timeout=1)
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertIn('timed out after 1s', result.detail)
        self.assertTrue(self._child_gone(), 'the child outlived the item')

    def test_a_trigger_s_flow_sh_does_not_outlive_the_timeout(self):
        self._slow('flow-run.sh')
        flow = self.root / 'flow.sh'
        flow.write_text('#!/usr/bin/env bash\n')
        with mock.patch.object(orchestration, '_flow_script',
                               return_value=flow):
            result = orchestration.run_flow_trigger(
                {'kind': 'flow_trigger', 'trigger': 'implement-complete'},
                {'tid': TID, 'env': {'PATH': os.environ['PATH']}},
                lib_dir=self.lib, timeout=1)
        self.assertEqual(result.status, orchestration.FAILED)
        self.assertIn('timed out after 1s', result.detail)
        self.assertTrue(self._child_gone(), 'flow.sh outlived the trigger')

    def test_the_runner_is_router_step_s_own(self):
        # One process-group runner, not a second copy of it.
        seen = []
        real = router_step.run_group

        def spy(argv, timeout, cwd=None, env=None):
            seen.append(Path(argv[1]).name)
            return real(argv, timeout, cwd=cwd, env=env)
        (self.lib / 'ok.sh').write_text('#!/usr/bin/env bash\nexit 0\n')
        with mock.patch.object(router_step, 'run_group', side_effect=spy):
            orchestration.run_bash_item(
                {'kind': 'bash', 'script': 'ok.sh'},
                {'tid': TID, 'env': {'PATH': os.environ['PATH']}},
                lib_dir=self.lib)
        self.assertEqual(seen, ['ok.sh'])


class FenceDirectoryTest(unittest.TestCase):
    """The item environment names the state dir and the log dir the way
    `spawn_worker` does, and the trigger carries `--state-dir`."""

    def test_ctx_values_win_over_fleetd_s_own_environment(self):
        env = orchestration.build_item_env(
            {'tid': TID, 'FLEET_STATE_DIR': '/s/state',
             'FLEET_PIPELINE_LOG_DIR': '/s/logs'},
            environ={'PATH': '/bin', 'FLEET_STATE_DIR': '/elsewhere'})
        self.assertEqual(env['FLEET_STATE_DIR'], '/s/state')
        self.assertEqual(env['FLEET_PIPELINE_LOG_DIR'], '/s/logs')

    def test_the_trigger_names_the_state_dir(self):
        seen = {}

        def fake(args, timeout, env, cwd=None):
            seen['args'] = list(args)
            return router_step.StepRun(0, 'FLOW_RC=0\n', '')
        with tempfile.TemporaryDirectory() as tmp:
            lib = Path(tmp)
            (lib / 'flow-run.sh').write_text('#!/usr/bin/env bash\n')
            flow = lib / 'flow.sh'
            flow.write_text('#!/usr/bin/env bash\n')
            with mock.patch.object(orchestration, '_flow_script',
                                   return_value=flow), \
                    mock.patch.object(orchestration, '_run_script', fake):
                orchestration.run_flow_trigger(
                    {'kind': 'flow_trigger', 'trigger': 'implement-complete'},
                    {'tid': TID, 'generation': 3,
                     'FLEET_STATE_DIR': '/s/state'}, lib_dir=lib)
        self.assertEqual(seen['args'][-5:],
                         ['implement-complete', '--generation', '3',
                          '--state-dir', '/s/state'])


if __name__ == '__main__':
    unittest.main()
