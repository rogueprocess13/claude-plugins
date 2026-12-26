"""fleetd warns when ticket-auto-pipeline is installed from another
marketplace than fleet-controller (plugin-repo-split D14;
marketplace_mix.py).

A scratch home with a plugin cache and an install record. The pipeline's
folder comes from the real resolver (`plugin_root.py`). Nothing leaves the
machine: the notifier is replaced.
"""

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))

from fleetd import marketplace_mix as mm  # noqa: E402
from fleetd import plugin_root  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _hermetic  # noqa: E402

PRIVATE, PUBLIC = 'private-market', 'public-market'
FLEET, PIPELINE = 'fleet-controller', 'ticket-auto-pipeline'
STATE_FILE = 'fleetd-marketplace.json'


def setUpModule():
    global _restore_env
    _restore_env = _hermetic.isolate()


def tearDownModule():
    _restore_env()


class _Base(unittest.TestCase):

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(os.path.realpath(tmp.name))
        self.home = self.tmp / 'home'
        self.state = self.tmp / 'state'
        self.state.mkdir()
        (self.home / '.claude' / 'plugins' / 'cache').mkdir(parents=True)
        self.record = {}

    def _plugin(self, folder, name):
        (folder / '.claude-plugin').mkdir(parents=True)
        (folder / '.claude-plugin' / 'plugin.json').write_text(
            json.dumps({'name': name, 'version': '1.0.0'}))
        return folder

    def install(self, name, market, updated='2026-01-02T00:00:00.000Z'):
        """An installed plugin: its cache folder and its record entry."""
        folder = self._plugin(self.home / '.claude' / 'plugins' / 'cache'
                              / market / name / '1.0.0', name)
        self.record[f'{name}@{market}'] = [{
            'scope': 'user', 'installPath': str(folder), 'version': '1.0.0',
            'lastUpdated': updated}]
        (self.home / '.claude' / 'plugins' / 'installed_plugins.json'
         ).write_text(json.dumps({'version': 2, 'plugins': self.record}))
        return folder

    def checkout(self, name):
        return self._plugin(self.tmp / 'src' / name, name)

    def resolve(self, own):
        """The pipeline's folder as the resolver names it for a fleetd
        whose own folder is `own`."""
        def _resolve():
            return plugin_root.plugin_root(
                PIPELINE, home=str(self.home), cwd=str(self.home),
                env={'HOME': str(self.home), 'PLUGIN_ROOT_SELF': str(own)},
                stderr=io.StringIO(), deployment_file='')
        return _resolve

    def find(self, own, **kwargs):
        return mm.find(own_root=str(own), home=str(self.home),
                       resolve=self.resolve(own), **kwargs)


class MarketplaceOf(_Base):

    def test_an_installed_folder_names_its_marketplace(self):
        folder = self.install(PIPELINE, PUBLIC)
        self.assertEqual(mm.marketplace_of(folder, self.home), PUBLIC)

    def test_a_folder_outside_the_cache_has_none(self):
        self.assertIsNone(mm.marketplace_of(self.checkout(PIPELINE),
                                            self.home))
        self.assertIsNone(mm.marketplace_of('', self.home))
        self.assertIsNone(mm.marketplace_of(
            self.home / '.claude' / 'plugins' / 'cache' / PUBLIC, self.home))

    def test_a_name_with_other_characters_is_not_known(self):
        folder = self.install(PIPELINE, 'bad name$(id)')
        self.assertIsNone(mm.marketplace_of(folder, self.home))


class Find(_Base):

    def test_same_marketplace_is_no_warning(self):
        own = self.install(FLEET, PRIVATE)
        self.install(PIPELINE, PRIVATE)
        self.assertIsNone(self.find(own))
        self.assertIsNone(self.find(own, isolated=True,
                                    worker_marketplace=PRIVATE))

    def test_another_marketplace_is_named(self):
        own = self.install(FLEET, PRIVATE)
        self.install(PIPELINE, PUBLIC)
        self.assertEqual(self.find(own), {
            'pipeline': PUBLIC, 'expected': PRIVATE, 'why': 'fleet'})

    def test_both_copies_the_newer_public_one_is_named(self):
        own = self.install(FLEET, PRIVATE)
        self.install(PIPELINE, PRIVATE, updated='2026-01-01T00:00:00.000Z')
        self.install(PIPELINE, PUBLIC, updated='2026-01-03T00:00:00.000Z')
        self.assertEqual(self.find(own)['pipeline'], PUBLIC)

    def test_isolated_workers_enable_another_marketplace(self):
        own = self.install(FLEET, PRIVATE)
        self.install(PIPELINE, PRIVATE)
        self.assertEqual(
            self.find(own, isolated=True, worker_marketplace='other-name'),
            {'pipeline': PRIVATE, 'expected': 'other-name',
             'why': 'workers'})
        # Not isolated: the name workers would enable is not used.
        self.assertIsNone(
            self.find(own, isolated=False, worker_marketplace='other-name'))

    def test_a_development_checkout_of_fleet_warns_about_nothing(self):
        own = self.checkout(FLEET)
        self.install(PIPELINE, PUBLIC)
        self.assertIsNone(self.find(own, isolated=True,
                                    worker_marketplace=PRIVATE))

    def test_a_development_root_of_the_pipeline_warns_about_nothing(self):
        own = self.install(FLEET, PRIVATE)
        dev = self.checkout(PIPELINE)
        lib = self.home / '.claude' / 'skills' / 'lib'
        lib.mkdir(parents=True)
        (lib / '.plugin-root').write_text(f'{dev}\n')
        self.install(PIPELINE, PUBLIC)
        self.assertEqual(self.resolve(own)(), str(dev))
        self.assertIsNone(self.find(own, isolated=True,
                                    worker_marketplace=PRIVATE))

    def test_no_pipeline_is_no_warning(self):
        own = self.install(FLEET, PRIVATE)
        self.assertIsNone(self.resolve(own)())
        self.assertIsNone(self.find(own, isolated=True,
                                    worker_marketplace=PRIVATE))

    def test_a_resolver_that_raises_is_no_warning(self):
        own = self.install(FLEET, PRIVATE)

        def boom():
            raise RuntimeError('x')
        self.assertIsNone(mm.find(own_root=str(own), home=str(self.home),
                                  resolve=boom))


class SupervisorStart(_Base):
    """One log line per start, one notice per pair, health and the file."""

    FOUND = {'pipeline': PUBLIC, 'expected': PRIVATE, 'why': 'fleet'}

    def _sup(self):
        sup = sup_mod.Supervisor(
            state_dir=str(self.state), pidfile=str(self.state / 'test.pid'),
            spawn_enabled=False, max_concurrent=3)
        sup._notify_version_drift = mock.Mock(return_value=True)
        return sup

    def _check(self, sup, found):
        err = io.StringIO()
        with redirect_stderr(err), redirect_stdout(io.StringIO()):
            got = sup.marketplace_check(find=lambda: found)
        return got, err.getvalue()

    def _file(self):
        return json.loads((self.state / STATE_FILE).read_text())

    def test_a_mix_is_logged_noticed_shown_and_never_refused(self):
        sup = self._sup()
        got, err = self._check(sup, dict(self.FOUND))
        self.assertEqual(got, self.FOUND)
        self.assertEqual(err.count('\n'), 1)
        self.assertIn(f'installed from marketplace {PUBLIC}', err)
        self.assertIn(f'fleet-controller from {PRIVATE}', err)
        sup._notify_version_drift.assert_called_once()
        self.assertEqual(
            sup._notify_version_drift.call_args.kwargs['thread'],
            'fleetd-marketplace')
        self.assertEqual(sup._health_state['marketplace_mix'], self.FOUND)
        state = self._file()
        self.assertEqual({k: state[k] for k in self.FOUND}, self.FOUND)
        self.assertIs(state['noticed'], True)
        self.assertEqual(state['pid'], os.getpid())

    def test_the_next_start_logs_again_and_sends_no_second_notice(self):
        self._check(self._sup(), dict(self.FOUND))
        again = self._sup()
        _, err = self._check(again, dict(self.FOUND))
        self.assertEqual(err.count('\n'), 1)
        again._notify_version_drift.assert_not_called()
        self.assertIs(self._file()['noticed'], True)

    def test_another_pair_gets_its_own_notice(self):
        self._check(self._sup(), dict(self.FOUND))
        other = self._sup()
        self._check(other, {'pipeline': PRIVATE, 'expected': 'other-name',
                            'why': 'workers'})
        other._notify_version_drift.assert_called_once()
        self.assertIn('FLEET_WORKER_PLUGIN_MARKETPLACE=' + PRIVATE,
                      other._notify_version_drift.call_args.args[0])

    def test_a_notice_that_was_not_sent_is_tried_at_the_next_start(self):
        first = self._sup()
        first._notify_version_drift.return_value = sup_mod.NOTICE_REFUSED
        self._check(first, dict(self.FOUND))
        self.assertIs(self._file()['noticed'], False)
        again = self._sup()
        self._check(again, dict(self.FOUND))
        again._notify_version_drift.assert_called_once()

    def test_no_mix_is_silent_and_removes_the_file(self):
        self._check(self._sup(), dict(self.FOUND))
        sup = self._sup()
        got, err = self._check(sup, None)
        self.assertIsNone(got)
        self.assertEqual(err, '')
        sup._notify_version_drift.assert_not_called()
        self.assertIsNone(sup._health_state['marketplace_mix'])
        self.assertFalse((self.state / STATE_FILE).exists())

    def test_a_check_that_raises_does_not_stop_the_start(self):
        sup = self._sup()

        def boom():
            raise RuntimeError('x')
        err = io.StringIO()
        with redirect_stderr(err), redirect_stdout(io.StringIO()):
            self.assertIsNone(sup.marketplace_check(find=boom))
        self.assertIn('marketplace check failed', err.getvalue())

    def test_a_source_checkout_finds_nothing_by_itself(self):
        # The default lookup, from this checkout: not under a plugin cache.
        sup = self._sup()
        err = io.StringIO()
        with redirect_stderr(err), redirect_stdout(io.StringIO()):
            self.assertIsNone(sup.marketplace_check())
        self.assertEqual(err.getvalue(), '')

    def test_run_observe_checks_once_after_the_self_check(self):
        import inspect
        body = inspect.getsource(sup_mod.Supervisor.run_observe)
        self.assertEqual(body.count('self.marketplace_check()'), 1)
        self.assertLess(body.index('self.self_check_cycle(force=True)'),
                        body.index('self.marketplace_check()'))
        self.assertLess(body.index('self.marketplace_check()'),
                        body.index('self.maybe_spawn_otel()'))

    def test_health_has_the_key(self):
        import inspect
        self.assertIn("'marketplace_mix': state.get('marketplace_mix')",
                      inspect.getsource(sup_mod))


if __name__ == '__main__':
    unittest.main()
