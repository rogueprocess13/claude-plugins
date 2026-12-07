"""fleetd passes the pipeline's pinned Playwright MCP server to workers that
may run VERIFY (follow-up to GitHub #913): `_worker_playwright_mcp_args`,
its wiring into `_build_worker_cmd`, and the argv facts stamped into the
worker's environment (`_worker_env_from_argv`).

Hermetic: every test pins the definition file and the cwd it judges, so the
developer's own plugin cache and any `.mcp.json` above the checkout never
decide a result.
"""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import supervisor as sup  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
SHIPPED = REPO / 'ticket-auto-pipeline' / 'mcp' / 'playwright.json'


class _World(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.cwd = self.root / 'tickets'
        self.cwd.mkdir()
        self.cfg = self.root / 'playwright.json'
        self.cfg.write_text(json.dumps({'mcpServers': {'playwright': {
            'command': 'npx', 'args': ['-y', '@playwright/mcp@0.0.1']}}}))
        env = {'FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG': str(self.cfg)}
        self._env = mock.patch.dict(os.environ, env)
        self._env.start()
        self._on = mock.patch.object(sup, 'FLEET_WORKER_PLAYWRIGHT_MCP', True)
        self._on.start()
        self._cwd = os.getcwd()
        os.chdir(self.cwd)

    def tearDown(self):
        os.chdir(self._cwd)
        self._on.stop()
        self._env.stop()
        self._tmp.cleanup()

    def project_server(self, where, servers):
        (where / '.mcp.json').write_text(json.dumps({'mcpServers': servers}))


class TestPlaywrightMcpArgs(_World):
    def test_whole_ticket_worker_gets_the_pinned_config(self):
        self.assertEqual(sup._worker_playwright_mcp_args('', phase=None),
                         ['--mcp-config', str(self.cfg)])

    def test_verify_phase_worker_gets_it(self):
        self.assertEqual(sup._worker_playwright_mcp_args('', phase='VERIFY'),
                         ['--mcp-config', str(self.cfg)])

    def test_other_phase_workers_do_not(self):
        for phase in ('APPRAISE', 'EXEC', 'IMPLEMENT', 'PR-REVIEW',
                      'MAINTENANCE', 'INSPECTOR', 'PRESCAN'):
            self.assertEqual(sup._worker_playwright_mcp_args('', phase=phase), [],
                             phase)

    def test_flag_off_passes_nothing(self):
        with mock.patch.object(sup, 'FLEET_WORKER_PLAYWRIGHT_MCP', False):
            self.assertEqual(sup._worker_playwright_mcp_args(''), [])

    def test_project_playwright_server_wins(self):
        """Live-tested: --mcp-config would silently override the project's
        own `playwright`, so fleetd passes nothing then."""
        self.project_server(self.cwd, {'playwright': {'command': 'npx'}})
        self.assertEqual(sup._worker_playwright_mcp_args(''), [])

    def test_ancestor_project_server_counts(self):
        """Claude Code loads an ancestor's .mcp.json too (live-tested)."""
        self.project_server(self.root, {'playwright': {'command': 'npx'}})
        self.assertEqual(sup._worker_playwright_mcp_args(''), [])

    def test_other_project_servers_do_not_count(self):
        self.project_server(self.cwd, {'gitnexus': {'command': 'x'},
                                       'playwright-extra': {}})
        self.assertEqual(sup._worker_playwright_mcp_args(''),
                         ['--mcp-config', str(self.cfg)])

    def test_unparseable_project_file_is_ignored(self):
        (self.cwd / '.mcp.json').write_text('{not json')
        self.assertEqual(sup._worker_playwright_mcp_args(''),
                         ['--mcp-config', str(self.cfg)])

    def test_claude_cmd_with_its_own_mcp_config_wins(self):
        for cmd in ('claude --mcp-config /x.json', 'claude --strict-mcp-config'):
            self.assertEqual(sup._worker_playwright_mcp_args(cmd), [], cmd)

    def test_missing_definition_passes_nothing(self):
        with mock.patch.dict(os.environ, {
                'FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG': str(self.root / 'nope')}), \
                mock.patch.object(sup, '_playwright_mcp_missing_warned', True):
            self.assertEqual(sup._worker_playwright_mcp_args(''), [])


class TestBuildWorkerCmd(_World):
    def test_mcp_config_is_the_last_argument(self):
        """--mcp-config is variadic: nothing may follow its value."""
        cmd = sup._build_worker_cmd('CRE-9', claude_bin='claude')
        self.assertEqual(cmd[-2:], ['--mcp-config', str(self.cfg)])

    def test_phase_workers(self):
        verify = sup._build_worker_cmd('CRE-9', claude_bin='claude',
                                       prompt='/v', phase='VERIFY')
        implement = sup._build_worker_cmd('CRE-9', claude_bin='claude',
                                          prompt='/i', phase='IMPLEMENT')
        self.assertIn('--mcp-config', verify)
        self.assertNotIn('--mcp-config', implement)

    def test_worker_env_reads_back_the_argv(self):
        cmd = sup._build_worker_cmd('CRE-9', claude_bin='claude')
        env = sup._worker_env_from_argv(cmd)
        self.assertEqual(env.get('FLEET_PLAYWRIGHT_MCP_CONFIG'), str(self.cfg))
        if sup.FLEET_WORKER_ISOLATE_SETTINGS:
            self.assertEqual(env.get('FLEET_WORKER_SETTING_SOURCES'),
                             'project,local')
        self.assertEqual(sup._worker_env_from_argv(['claude', '-p', 'x']), {})


class TestShippedDefinition(unittest.TestCase):
    def test_pinned_headless_isolated_chromium(self):
        server = json.loads(SHIPPED.read_text())['mcpServers']['playwright']
        args = server['args']
        pkg = [a for a in args if a.startswith('@playwright/mcp')]
        self.assertEqual(len(pkg), 1)
        self.assertRegex(pkg[0], r'^@playwright/mcp@\d+\.\d+\.\d+$')
        for flag in ('--headless', '--isolated'):
            self.assertIn(flag, args)
        self.assertEqual(args[args.index('--browser') + 1], 'chromium')

    def test_resolver_falls_back_to_this_checkout(self):
        empty = Path(tempfile.mkdtemp())
        try:
            with mock.patch.dict(os.environ, {'CLAUDE_SKILLS_LIB': str(empty)}), \
                    mock.patch('fleetd.phase_dispatch._newest_installed_ticket_auto_pipeline_root',
                               return_value=None):
                os.environ.pop('FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG', None)
                self.assertEqual(sup._playwright_mcp_config_path(), SHIPPED)
        finally:
            empty.rmdir()

    def _plugin(self, root):
        (root / 'mcp').mkdir(parents=True)
        (root / '.claude-plugin').mkdir()
        (root / 'mcp' / 'playwright.json').write_text('{}')
        (root / '.claude-plugin' / 'plugin.json').write_text(
            '{"name": "ticket-auto-pipeline"}')

    def test_resolver_prefers_the_recorded_development_root(self):
        """A development root in <skills lib>/.plugin-root, for a fleetd that
        is not itself a checkout (PLUGIN_ROOT_SELF names a folder that is no
        plugin, as an installed fleetd's own tree has no sibling plugin)."""
        tmp = Path(tempfile.mkdtemp())
        lib = tmp / 'lib'
        root = tmp / 'plugin'
        home = tmp / 'home'
        self._plugin(root)
        lib.mkdir()
        home.mkdir()
        (lib / '.plugin-root').write_text(f'{root}\n')
        with mock.patch.dict(os.environ, {
                'CLAUDE_SKILLS_LIB': str(lib), 'HOME': str(home),
                'PLUGIN_ROOT_SELF': str(tmp / 'no-plugin')}):
            os.environ.pop('FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG', None)
            os.environ.pop('FLEET_GENERATION', None)
            os.environ.pop('FLEET_WORKER_PID', None)
            self.assertEqual(sup._playwright_mcp_config_path(),
                             root / 'mcp' / 'playwright.json')

    def test_resolver_follows_the_install_record_not_a_newer_folder(self):
        """.plugin-root names an older cached version and the cache holds a
        newer unrecorded one: the recorded install's file is used."""
        tmp = Path(tempfile.mkdtemp())
        home = tmp / 'home'
        lib = home / '.claude' / 'skills' / 'lib'
        cache = (home / '.claude' / 'plugins' / 'cache' / 'mkt'
                 / 'ticket-auto-pipeline')
        lib.mkdir(parents=True)
        for version in ('1.0.0', '2.0.0', '3.0.0'):
            self._plugin(cache / version)
        (home / '.claude' / 'plugins' / 'installed_plugins.json').write_text(
            json.dumps({'version': 2, 'plugins': {
                'ticket-auto-pipeline@mkt': [
                    {'installPath': str(cache / '2.0.0'), 'version': '2.0.0'}]}}))
        (lib / '.plugin-root').write_text(f"{cache / '1.0.0'}\n")
        with mock.patch.dict(os.environ, {
                'CLAUDE_SKILLS_LIB': str(lib), 'HOME': str(home),
                'PLUGIN_ROOT_SELF': str(tmp / 'no-plugin')}):
            os.environ.pop('FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG', None)
            os.environ.pop('FLEET_GENERATION', None)
            os.environ.pop('FLEET_WORKER_PID', None)
            self.assertEqual(sup._playwright_mcp_config_path(),
                             cache / '2.0.0' / 'mcp' / 'playwright.json')

    def test_a_checkout_fleetd_uses_the_checkout(self):
        """No override: fleetd from this checkout on a host with an install
        runs the checkout's definition."""
        tmp = Path(tempfile.mkdtemp())
        home = tmp / 'home'
        cache = (home / '.claude' / 'plugins' / 'cache' / 'mkt'
                 / 'ticket-auto-pipeline')
        self._plugin(cache / '2.0.0')
        (home / '.claude' / 'plugins' / 'installed_plugins.json').write_text(
            json.dumps({'version': 2, 'plugins': {
                'ticket-auto-pipeline@mkt': [
                    {'installPath': str(cache / '2.0.0'), 'version': '2.0.0'}]}}))
        with mock.patch.dict(os.environ, {'HOME': str(home)}):
            for name in ('FLEET_WORKER_PLAYWRIGHT_MCP_CONFIG', 'CLAUDE_SKILLS_LIB',
                         'PLUGIN_ROOT_SELF', 'PLUGIN_ROOT_FILE',
                         'FLEET_GENERATION', 'FLEET_WORKER_PID'):
                os.environ.pop(name, None)
            self.assertEqual(sup._playwright_mcp_config_path(), SHIPPED)


if __name__ == '__main__':
    unittest.main()
