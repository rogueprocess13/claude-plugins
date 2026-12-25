"""The `enforcement` item of a managed self-check (control-enforcement,
slice E4, task 5.7): it passes on a running managed fleetd, and with any one
part taken away it names that part and nothing starts."""

import sys
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import test_decision_http as th  # noqa: E402
import test_enforce_approvals as ea  # noqa: E402
from fleetd import decision_http  # noqa: E402
from fleetd import enforce  # noqa: E402
from fleetd import enforce_check  # noqa: E402
from fleetd import spawn_backend  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

Sup = sup_mod.Supervisor


class Check(ea._Case):

    def setUp(self):
        self.h = self.started()
        self.page = th.Page(self, self.h.sup)
        self.h.sup._health_server = self.page.server
        spawn_backend.get().remote_workers = True

    def code(self, spawner=''):
        return self.h.sup._self_check_managed(spawner)[2]

    def names(self, *parts):
        self.assertEqual(self.code(), '_'.join(
            ['ENFORCEMENT_INCOMPLETE', *parts]))

    def test_it_passes_and_leaves_nothing_behind(self):
        before, files = self.h.records(), self.files()
        for _ in range(3):
            self.assertEqual(self.code(), '')
        self.h.drain()
        self.assertEqual((self.h.records(), self.files(), self.h.forks,
                          self.h.waits()), (before, files, [], ''))
        self.assertNotIn('-', self.h.rec.index.tickets)
        self.assertEqual(decision_http._refused_told['count'], 0)

    def files(self):
        return sorted(str(p) for p in self.h.root.rglob('*'))

    def test_the_rule(self):
        yes = enforce.Answer(enforce.SPAWN, '')
        for name, bad in (
                ('judge', lambda i: yes),
                ('judge', lambda i: enforce.Answer(enforce.HOLD, 'x')),
                ('need', lambda *a: enforce.POLICY),
                ('ready', lambda *a: enforce.Ready(True, '')),
                ('merge_code', lambda *a: ''),
                ('judge', None)):
            with mock.patch.object(enforce, name, bad):
                self.assertIn('_RULE', self.code(), name)
        with mock.patch.object(enforce_check, '_rule', lambda sup: 'yes'):
            self.names('RULE')

    def test_the_guard(self):
        for name in ('_enforce_guard', '_enforce_guard_aux'):
            with mock.patch.object(Sup, name, lambda *a: None):
                self.names('GUARD')
            with mock.patch.object(Sup, name, side_effect=ValueError('x')):
                self.names('GUARD')
        for name in ('spawn_phase', 'spawn_router_aux'):
            with mock.patch.object(Sup, name, lambda self, *a: 1):
                self.names('GUARD')

    def test_the_code_is_read_for_the_name_only(self):
        # The limit the module's docstring states: a function that names
        # the guard and does not call it before the start passes.
        with mock.patch.object(
                Sup, 'spawn_phase', lambda self, *a: self._enforce_guard):
            self.assertEqual(self.code(), '')

    def test_the_judge(self):
        with mock.patch.object(Sup, '_judge_locked', lambda *a: (
                enforce.SPAWN, '', '')):
            self.names('JUDGE')
        for name in ('_judged_locked', '_dispatch_step_locked',
                     '_dispatch_sequence_locked', '_spawn_retry_locked'):
            with mock.patch.object(Sup, name, lambda self, *a: None):
                self.names('JUDGE')

    def test_the_routes(self):
        for name in ('do_GET', 'do_POST'):
            with mock.patch.object(sup_mod.HealthHandler, name,
                                   lambda self: self.send_error(404)):
                self.names('ROUTES')
        real = decision_http._route
        for gone in decision_http.ROUTES:
            method, path = gone.replace('<request>', '0' * 32).split()
            with mock.patch.object(decision_http, '_route', lambda *a: (
                    None if a == (method, path) else real(*a))):
                self.names('ROUTES')
        # A route that asks for no token is as bad as none.
        with mock.patch.object(decision_http, '_admit', lambda *a: None):
            self.names('ROUTES')

    def test_the_server(self):
        with mock.patch.object(sup_mod.HealthHandler, 'supervisor',
                               types.SimpleNamespace(
                                   _deployment=self.h.sup._deployment)):
            self.names('ROUTES')
        with mock.patch.object(sup_mod.HealthHandler, 'control_token', None):
            self.names('ROUTES')
        with mock.patch.object(self.h.sup, '_health_server', None):
            self.names('ROUTES')
        tcp = th.Page(self, self.h.sup, unix=False)
        with mock.patch.object(self.h.sup, '_health_server', tcp.server):
            self.names('ROUTES')
        self.page.server.shutdown()
        self.names('ROUTES')

    def test_the_spawner(self):
        self.assertEqual(self.code('NO_SPAWNER_SOCKET'),
                         'ENFORCEMENT_INCOMPLETE_SPAWNER')
        spawn_backend.get().remote_workers = False
        self.names('SPAWNER')

    def test_the_code_fits(self):
        with mock.patch.object(enforce_check, '_rule', None), \
                mock.patch.object(enforce_check, '_guard', None), \
                mock.patch.object(enforce_check, '_judge', None), \
                mock.patch.object(enforce_check, '_routes', None):
            code = self.code('x')
        self.assertEqual(code, 'ENFORCEMENT_INCOMPLETE_RULE_GUARD_JUDGE_'
                               'ROUTES_SPAWNER')
        self.assertRegex(code, r'^[A-Z][A-Z0-9_]{0,63}$')

    def test_a_busy_ledger_is_a_refusal_and_no_gap(self):
        with mock.patch.object(Sup, '_enforce_busy', lambda self: True):
            self.assertEqual(self.code(), '')


if __name__ == '__main__':
    unittest.main()
