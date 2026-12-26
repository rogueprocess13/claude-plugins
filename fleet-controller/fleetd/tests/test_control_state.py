"""fleetd/control_state.py: the roots and the paths of the kinds that move.

Three things are held here:

1. With `FLEET_CONTROL_STATE_DIR` unset every function returns today's
   directory and every path is the old expression. (`LIVE` is True since
   the start-up refusals exist; the `LIVE` False branch is still held, as
   the comparison with the layout before.)
2. The shared case table (`fixtures/state-files/root-cases.tsv`), which
   `lib/tests/test-fleet-control-dir.sh` runs against the bash helpers.
3. The callers, with the setting unset: the supervisor's stop files, hook
   record and pidfile, and the pusher's cursor and lock, are created and
   read at the paths recorded before the resolver existed. This is a
   function-level characterisation, not a whole fleetd cycle. The split
   layout's callers are in test_exchange.py.
"""
import fnmatch
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_state as cs  # noqa: E402
from fleetd import pusher  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402

FLEETD = Path(__file__).resolve().parent.parent
CASES = Path(__file__).resolve().parent / 'fixtures' / 'state-files' / (
    'root-cases.tsv')
CATALOGUE = FLEETD / 'state_files.tsv'
REFUSED = '!refused'


def load_cases():
    rows = []
    for line in CASES.read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            rows.append(line.split('\t'))
    return rows


def catalogue_patterns():
    by_kind = {}
    for line in CATALOGUE.read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            fields = line.split('\t')
            by_kind.setdefault(fields[0], []).append(fields[1])
    return by_kind


class _Sandbox(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        for name in ('state', 'ws', 'ctl', 'xch', 'logs', 'other', 'repos'):
            (self.root / name).mkdir()
        (self.root / 'ctl-link').symlink_to(self.root / 'ctl')
        (self.root / 'xch-link').symlink_to(self.root / 'xch')
        self._cwd = os.getcwd()
        os.chdir(self.root)
        self.addCleanup(os.chdir, self._cwd)

    def live(self, on=True):
        patcher = mock.patch.object(cs, 'LIVE', on)
        patcher.start()
        self.addCleanup(patcher.stop)


class Live(unittest.TestCase):

    def test_live_is_on(self):
        # Flipped in the release that added the start-up refusals.
        self.assertIs(cs.LIVE, True)

    def test_unset_is_today(self):
        env = {cs.EXCHANGE_SETTING: '/somewhere/xch'}
        self.assertFalse(cs.split(env))
        self.assertFalse(cs.split({}))
        self.assertEqual(cs.control_root('st', env), Path('st'))
        self.assertEqual(cs.exchange_dir('st', 'T-1', env), Path('st'))
        self.assertEqual(
            cs.path('hook-record', 'st', env, tid='T-1', generation=2),
            Path('st') / 'T-1-gen2-hook.json')


class NotLive(_Sandbox):
    """The branch before the flip: the settings are not read."""

    def setUp(self):
        super().setUp()
        self.live(False)

    def test_the_settings_change_nothing(self):
        env = {cs.CONTROL_SETTING: str(self.root / 'ctl'),
               cs.EXCHANGE_SETTING: str(self.root / 'xch')}
        state = str(self.root / 'state')
        self.assertFalse(cs.split(env))
        self.assertEqual(cs.control_root(state, env), Path(state))
        self.assertEqual(cs.exchange_root(state, env), Path(state))
        self.assertEqual(cs.exchange_dir(state, 'T-1', env), Path(state))
        self.assertEqual(cs.log_dir(state, env), Path(state))

    def test_a_broken_setting_is_not_even_looked_at(self):
        env = {cs.CONTROL_SETTING: 'relative/ctl'}
        self.assertEqual(cs.control_root('st', env), Path('st'))
        self.assertEqual(cs.exchange_dir('st', 'T-1', env), Path('st'))

    def test_the_state_dir_comes_back_as_given(self):
        # Not resolved, not made absolute: a path built from it is the old one.
        self.assertEqual(str(cs.control_root('./logs', {})), 'logs')
        self.assertEqual(str(cs.control_root('rel/state', {})), 'rel/state')
        link = self.root / 'ctl-link'
        self.assertEqual(cs.control_root(link, {}), link)

    def test_every_path_is_the_old_expression(self):
        state = self.root / 'state'
        env = {cs.CONTROL_SETTING: str(self.root / 'ctl'),
               cs.EXCHANGE_SETTING: str(self.root / 'xch')}
        tid, gen = 'T-1', 3
        want = {
            ('hook-record', (('generation', gen), ('tid', tid))):
                Path(state) / f'{tid}-gen{gen}-hook.json',
            ('stop-file', (('stop_type', 'pinger'), ('tid', tid))):
                Path(state) / f'ticket-auto-{tid}-pinger-stop',
            ('stop-file', (('stop_type', 'watchdog'), ('tid', tid))):
                Path(state) / f'ticket-auto-{tid}-watchdog-stop',
            ('bg-ledger', (('tid', tid),)):
                Path(state) / f'ticket-auto-{tid}-bgpids.txt',
            ('notify-state', (('name', 'hold-notify'), ('tid', tid))):
                Path(state) / f'{tid}-hold-notify.json',
            ('notify-state', (('name', 'slack-thread'), ('tid', tid))):
                Path(state) / f'{tid}-slack-thread.json',
        }
        for (kind, parts), expected in want.items():
            with self.subTest(kind=kind, parts=parts):
                self.assertEqual(
                    cs.path(kind, state, env, **dict(parts)), expected)

    def test_the_cursor_is_beside_the_outbox_and_the_pidfile_in_scratch(self):
        logs = self.root / 'logs'
        self.assertEqual(
            cs.path('board-cursor', log_dir=logs, tid='T-1', board='linear',
                    ext='json'),
            Path(logs) / '.T-1-cursor-linear.json')
        self.assertEqual(
            cs.path('board-cursor', log_dir=str(logs), tid='T-1',
                    board='linear', ext='lock'),
            Path(logs) / '.T-1-cursor-linear.lock')
        self.assertEqual(cs.path('pidfile', scratch=self.root / 'other'),
                         self.root / 'other' / 'fleetd.pid')

    def test_an_unknown_kind_and_a_missing_part_raise(self):
        with self.assertRaises(KeyError):
            cs.path('pipeline-log', 'st', tid='T-1')
        with self.assertRaises(KeyError):
            cs.path('hook-record', 'st', tid='T-1')


class Catalogue(unittest.TestCase):

    def test_every_kind_is_a_catalogue_kind(self):
        known = catalogue_patterns()
        for kind in cs.kinds():
            with self.subTest(kind=kind):
                self.assertIn(kind, known)

    def test_todays_names_match_the_catalogue(self):
        known = catalogue_patterns()
        samples = {
            'hook-record': dict(tid='T-1', generation=2),
            'stop-file': dict(tid='T-1', stop_type='pinger'),
            'bg-ledger': dict(tid='T-1'),
            'hook-accepted': dict(tid='T-1', generation=2),
            'notify-state': dict(tid='T-1', name='gate-held-notify'),
            'board-cursor': dict(tid='T-1', board='linear', ext='json',
                                 log_dir='logs'),
            'pidfile': dict(scratch='scratch'),
            'ledger': {},
            'ledger-blobs': {},
            'ledger-pending': {},
            'facts': {},
            'control-hold': {},
            'merge-observations': {},
            'facts-status': {},
            'facts-switch': {},
            'queue-waits-switch': {},
            'self-check': {},
            'spawn-hold': {},
            'gate-fetch-probes': {},
            'start-book': {},
            'ticket-cap': {},
            'ticket-cap-last': {},
            'marketplace-mix': {},
        }
        self.assertEqual(sorted(samples), cs.kinds())
        for kind, parts in samples.items():
            with self.subTest(kind=kind):
                built = cs.path(kind, 'st', {}, **parts)
                # The name relative to its directory: a kind below a
                # folder of the state directory (`control-ledger/blobs`)
                # is listed with that folder.
                base = {'board-cursor': 'logs', 'pidfile': 'scratch'}.get(
                    kind, 'st')
                name = str(built.relative_to(base))
                self.assertTrue(
                    any(fnmatch.fnmatchcase(name, p) for p in known[kind]),
                    (name, known[kind]))


class LogDir(_Sandbox):
    """Not live, `log_dir` is the supervisor's own answer."""

    def _both(self, state_dir, env):
        with mock.patch.dict(os.environ, env, clear=False):
            for name in ('FLEET_PIPELINE_LOG_DIR', 'REPOS_ROOT'):
                if name not in env:
                    os.environ.pop(name, None)
            return (cs.log_dir(state_dir),
                    sup_mod._pipeline_log_dir(state_dir))

    def test_equal_to_the_supervisors_helper(self):
        root = self.root
        anchored = root / 'repos'
        (anchored / '.ticket-auto').mkdir()
        (anchored / '.ticket-auto' / 'log-dir').write_text(
            f'{root}/logs\n')
        cases = [
            (str(root / 'state'), {}),
            ('state', {}),
            (str(root / 'state'), {'FLEET_PIPELINE_LOG_DIR': f'{root}/logs'}),
            (str(root / 'state'), {'FLEET_PIPELINE_LOG_DIR': 'logs'}),
            (str(root / 'state'), {'FLEET_PIPELINE_LOG_DIR': f'{root}/state'}),
            (str(root / 'state'), {'REPOS_ROOT': str(anchored)}),
            (str(root / 'logs'), {'REPOS_ROOT': str(anchored)}),
            (str(root / 'ctl-link'), {}),
        ]
        for state_dir, env in cases:
            with self.subTest(state_dir=state_dir, env=env):
                mine, theirs = self._both(state_dir, env)
                self.assertEqual(mine, theirs)
                self.assertEqual(str(mine), str(theirs))

    def test_an_unresolvable_path_reads_as_the_state_dir(self):
        with mock.patch.object(cs._log_dir_mod, 'resolve_log_dir',
                               side_effect=RuntimeError('loop')):
            self.assertEqual(cs.log_dir('st', {}), Path('st'))

    def test_split_takes_the_setting_only_and_never_the_anchor(self):
        self.live()
        root = self.root
        (root / 'repos' / '.ticket-auto').mkdir()
        (root / 'repos' / '.ticket-auto' / 'log-dir').write_text(
            f'{root}/other\n')
        env = {cs.CONTROL_SETTING: f'{root}/ctl',
               'REPOS_ROOT': f'{root}/repos'}
        with self.assertRaises(cs.ControlStateError):
            cs.log_dir(f'{root}/state', env)
        env['FLEET_PIPELINE_LOG_DIR'] = 'logs'
        with self.assertRaises(cs.ControlStateError):
            cs.log_dir(f'{root}/state', env)
        env['FLEET_PIPELINE_LOG_DIR'] = f'{root}/logs/'
        self.assertEqual(cs.log_dir(f'{root}/state', env), root / 'logs')


class CaseTable(_Sandbox):
    """The rows the bash helpers are held to as well."""

    def _value(self, text):
        return None if text == '-' else text.replace('@R@', str(self.root))

    def _answer(self, fn, *args):
        try:
            return str(fn(*args))
        except cs.ControlStateError:
            return REFUSED

    def test_the_table_has_the_named_cases(self):
        names = [row[0] for row in load_cases()]
        self.assertEqual(len(names), len(set(names)))
        for name in ('today-relative-workspace', 'split-relative-control',
                     'split-trailing-slash', 'split-symlinked-root',
                     'split-anchor-present-and-ignored'):
            self.assertIn(name, names)
        for row in load_cases():
            self.assertEqual(len(row), 11, row)

    def test_every_row(self):
        for row in load_cases():
            (name, live, state, ws, control, exchange, log, anchor,
             want_control, want_exchange, want_log) = row
            with self.subTest(case=name):
                env = {'REPOS_ROOT': f'{self.root}/repos'}
                for key, text in ((cs.CONTROL_SETTING, control),
                                  (cs.EXCHANGE_SETTING, exchange),
                                  (cs.LOG_SETTING, log)):
                    if self._value(text) is not None:
                        env[key] = self._value(text)
                anchor_file = self.root / 'repos' / '.ticket-auto' / 'log-dir'
                anchor_file.parent.mkdir(exist_ok=True)
                if self._value(anchor) is None:
                    anchor_file.unlink(missing_ok=True)
                else:
                    anchor_file.write_text(self._value(anchor) + '\n')
                # fleetd's state dir: FLEET_STATE_DIR, else the workspace.
                state_dir = self._value(state) or self._value(ws)
                with mock.patch.object(cs, 'LIVE', live == '1'):
                    self.assertEqual(
                        self._answer(cs.control_root, state_dir, env),
                        self._value(want_control))
                    self.assertEqual(
                        self._answer(cs.exchange_dir, state_dir, 'T-1', env),
                        self._value(want_exchange))
                    self.assertEqual(
                        self._answer(cs.log_dir, state_dir, env),
                        self._value(want_log))


class Split(_Sandbox):
    """The other branch, which a later release switches on."""

    def setUp(self):
        super().setUp()
        self.live()
        self.env = {cs.CONTROL_SETTING: f'{self.root}/ctl',
                    cs.EXCHANGE_SETTING: f'{self.root}/xch'}
        self.state = self.root / 'state'

    def test_exchange_kinds_get_a_directory_per_ticket_and_short_names(self):
        xch = self.root / 'xch' / 'T-1'
        self.assertEqual(
            cs.path('hook-record', self.state, self.env, tid='T-1',
                    generation=4), xch / 'gen4-hook.json')
        self.assertEqual(
            cs.path('stop-file', self.state, self.env, tid='T-1',
                    stop_type='watchdog'), xch / 'watchdog-stop')
        self.assertEqual(
            cs.path('bg-ledger', self.state, self.env, tid='T-1'),
            xch / 'bgpids.txt')

    def test_control_kinds_go_to_the_control_root(self):
        ctl = self.root / 'ctl'
        self.assertEqual(
            cs.path('hook-accepted', self.state, self.env, tid='T-1',
                    generation=4), ctl / 'T-1-gen4-hook.accepted.json')
        self.assertEqual(
            cs.path('notify-state', self.state, self.env, tid='T-1',
                    name='hold-notify'), ctl / 'T-1-hold-notify.json')

    def test_the_cursor_and_the_pidfile_are_in_the_control_root(self):
        # The pipeline's board-cursor.sh follows the same setting, so the
        # cursor and its lock are in the control root; `log_dir` is not
        # needed and not read. The pidfile is there too; the scratch part
        # is not read (the lock's probe of the old place is in
        # test_state_layout.py).
        for ext in ('json', 'lock'):
            self.assertEqual(
                cs.path('board-cursor', None, self.env, tid='T-1',
                        board='linear', ext=ext,
                        log_dir=self.root / 'logs'),
                self.root / 'ctl' / f'.T-1-cursor-linear.{ext}')
        self.assertEqual(
            cs.path('board-cursor', None, self.env, tid='T-1',
                    board='linear', ext='json'),
            self.root / 'ctl' / '.T-1-cursor-linear.json')
        self.assertFalse(hasattr(cs, '_NOT_MOVED_YET'))
        self.assertEqual(
            cs.path('pidfile', self.state, self.env,
                    scratch=self.root / 'other'),
            self.root / 'ctl' / 'fleetd.pid')
        self.assertEqual(cs.path('pidfile', None, self.env),
                         self.root / 'ctl' / 'fleetd.pid')

    def test_the_control_facts_kinds_are_in_the_control_root(self):
        ctl = self.root / 'ctl'
        for kind, name in (('ledger', 'control-ledger'),
                           ('ledger-blobs', 'control-ledger/blobs'),
                           ('ledger-pending', 'ledger-pending.jsonl'),
                           ('facts', 'ticket-facts'),
                           ('control-hold', 'control-holds.json'),
                           ('merge-observations',
                            'merge-observations.jsonl')):
            with self.subTest(kind=kind):
                self.assertEqual(cs.path(kind, self.state, self.env),
                                 ctl / name)
                self.assertEqual(cs.path(kind, self.state, {}),
                                 self.state / name)

    def test_the_ledger_is_not_an_in_use_pattern(self):
        # Design D10: the migration moves the whole state directory; a
        # ledger alone does not mark a deployment as in use.
        self.assertEqual(cs._IN_USE_PATTERNS, (
            'fleet-*-spawn-queue.jsonl', '*-fence', '*-run.json',
            '*-last-generation', '*-post-dispatch.json', 'kill-requests'))

    def test_the_accepted_copy_is_never_the_hook_record(self):
        record = cs.path('hook-record', self.state, self.env, tid='T-1',
                         generation=1)
        accepted = cs.path('hook-accepted', self.state, self.env, tid='T-1',
                           generation=1)
        self.assertNotEqual(record.name, accepted.name)
        self.assertNotEqual(record.parent, accepted.parent)

    def test_a_refusal_names_the_setting_and_not_its_value(self):
        marker = 'zz-marker-value'
        for env in ({cs.CONTROL_SETTING: marker},
                    {cs.CONTROL_SETTING: f'{self.root}/ctl',
                     cs.EXCHANGE_SETTING: marker},
                    {cs.CONTROL_SETTING: f'{self.root}/ctl'}):
            with self.subTest(env=sorted(env)):
                with self.assertRaises(cs.ControlStateError) as caught:
                    cs.exchange_dir(self.state, 'T-1', env)
                self.assertNotIn(marker, str(caught.exception))
                self.assertIn('FLEET_', str(caught.exception))

    def test_resolving_creates_nothing(self):
        before = sorted(p.name for p in self.root.rglob('*'))
        cs.exchange_dir(self.state, 'T-9', self.env)
        cs.path('stop-file', self.state, self.env, tid='T-9',
                stop_type='pinger')
        self.assertEqual(sorted(p.name for p in self.root.rglob('*')), before)


class Callers(_Sandbox):
    """fleetd's own code still creates and reads the recorded paths."""

    def setUp(self):
        super().setUp()
        self.state = self.root / 'state'
        # The control setting is unset; an exchange setting alone is not
        # read (test_exchange.py holds the split layout).
        patcher = mock.patch.dict(os.environ, {
            cs.EXCHANGE_SETTING: f'{self.root}/xch'})
        patcher.start()
        self.addCleanup(patcher.stop)
        os.environ.pop(cs.CONTROL_SETTING, None)

    def _files(self):
        return sorted(str(p.relative_to(self.root))
                      for p in self.root.rglob('*') if p.is_file())

    def test_stop_files_are_created_in_the_state_dir(self):
        sup_mod._write_stop_files('T-1', str(self.state))
        self.assertEqual(self._files(), [
            'state/ticket-auto-T-1-pinger-stop',
            'state/ticket-auto-T-1-watchdog-stop'])
        # Idempotent, and a missing directory is not an error.
        sup_mod._write_stop_files('T-1', str(self.state))
        sup_mod._write_stop_files('T-1', str(self.root / 'absent'))
        self.assertEqual(len(self._files()), 2)

    def test_the_hook_record_is_read_from_the_state_dir(self):
        (self.state / 'T-1-gen2-hook.json').write_text(
            json.dumps({'last_assistant_message': 'here'}))
        (self.root / 'xch' / 'T-1').mkdir()
        (self.root / 'xch' / 'T-1' / 'gen2-hook.json').write_text(
            json.dumps({'last_assistant_message': 'not this one'}))
        self.assertEqual(
            sup_mod._read_hook_capture(str(self.state), 'T-1', 2),
            {'last_assistant_message': 'here'})
        self.assertEqual(
            sup_mod._read_hook_capture(str(self.state), 'T-1', 3), {})

    def test_the_default_pidfile_is_in_the_scratch_dir(self):
        scratch = self.root / 'other'
        with mock.patch.object(sup_mod._phase_mod, 'ticket_tmp_dir',
                               return_value=scratch):
            self.assertEqual(sup_mod._default_pidfile(),
                             scratch / 'fleetd.pid')

    def test_the_pusher_reads_and_locks_the_cursor_beside_the_outbox(self):
        logs = self.root / 'logs'
        (logs / '.T-1-cursor-linear.json').write_text(json.dumps({'seq': 7}))
        (self.root / 'ctl' / '.T-1-cursor-linear.json').write_text(
            json.dumps({'seq': 99}))
        self.assertEqual(pusher._cursor_seq_fast(str(logs), 'T-1', 'linear'),
                         7)
        lock = pusher._CursorLock(str(logs), 'T-1', 'linear')
        self.assertEqual(Path(lock._path), logs / '.T-1-cursor-linear.lock')


if __name__ == '__main__':
    sys.exit(unittest.main())
