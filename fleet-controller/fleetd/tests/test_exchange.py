"""fleetd/exchange.py and its callers in the split layout
(`FLEET_CONTROL_STATE_DIR` set): the ticket's exchange directory, the stop
files, and the ingest of the Stop hook's record.

Held here:

- Unset, nothing is made and every path is the one used before.
- A hook record is read once, for the generation asked and no other, stored
  as fleetd's own copy in the control root under another name, and removed
  from the exchange directory. A second ingest returns the copy.
- A record that exists before its worker starts is removed (pre-plant).
- A link, a second hard link, a FIFO, an oversized or malformed record is
  removed where it can be, reported once, and nothing is stored.
- A ticket directory replaced by a link is refused: nothing is read, written
  or removed through it.
- Nothing raises into the caller.
- A worker gets the exchange setting only in the split layout.
"""
import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stderr
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import control_state as cs  # noqa: E402
from fleetd import exchange  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd import worker_file  # noqa: E402

MSG = 'last_assistant_message'


class _Sandbox(unittest.TestCase):
    split = True

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name).resolve()
        for name in ('state', 'ctl', 'xch', 'logs', 'outside'):
            (self.root / name).mkdir()
        self.ctl, self.xch = self.root / 'ctl', self.root / 'xch'
        env = {cs.EXCHANGE_SETTING: str(self.xch),
               cs.LOG_SETTING: str(self.root / 'logs')}
        if self.split:
            env[cs.CONTROL_SETTING] = str(self.ctl)
        patcher = mock.patch.dict(os.environ, env)
        patcher.start()
        self.addCleanup(patcher.stop)
        if not self.split:
            os.environ.pop(cs.CONTROL_SETTING, None)
        # The state directory fleetd runs on: the control root when split.
        self.state = self.ctl if self.split else self.root / 'state'
        worker_file._reported.clear()
        worker_file._warned.clear()

    def files(self):
        return sorted(str(p.relative_to(self.root))
                      for p in self.root.rglob('*') if not p.is_dir())

    def record(self, tid='T-1', gen=2, body=None):
        (self.xch / tid).mkdir(exist_ok=True)
        path = self.xch / tid / f'gen{gen}-hook.json'
        path.write_text(json.dumps({MSG: 'a question'}) if body is None
                        else body)
        return path

    def quiet(self, call, *args):
        err = io.StringIO()
        with redirect_stderr(err):
            result = call(*args)
        return result, err.getvalue()


class Unset(_Sandbox):
    split = False

    def test_prepare_makes_nothing(self):
        self.assertTrue(exchange.prepare(self.state, 'T-1', 1))
        self.assertEqual(self.files(), [])
        self.assertEqual(list(self.xch.iterdir()), [])

    def test_stop_files_and_record_are_where_they_were(self):
        exchange.write_stop_files(self.state, 'T-1')
        (self.state / 'T-1-gen2-hook.json').write_text(
            json.dumps({MSG: 'here', 'other': 1}))
        self.assertEqual(
            exchange.ingest_hook_record(self.state, 'T-1', 2),
            {MSG: 'here', 'other': 1})
        # Read, not consumed, and no copy made.
        self.assertEqual(self.files(), [
            'state/T-1-gen2-hook.json',
            'state/ticket-auto-T-1-pinger-stop',
            'state/ticket-auto-T-1-watchdog-stop'])

    def test_a_worker_gets_no_exchange_setting(self):
        env = sup_mod._build_worker_env(
            ['claude'], 'T-1', 1, str(self.state), str(self.root / 'logs'),
            None, None, None)
        self.assertNotIn(cs.EXCHANGE_SETTING, env)


class Prepare(_Sandbox):

    def test_makes_the_tickets_directory_private(self):
        self.assertTrue(exchange.prepare(self.state, 'T-1', 1))
        made = self.xch / 'T-1'
        self.assertTrue(made.is_dir())
        self.assertEqual(made.stat().st_mode & 0o777, 0o700)
        self.assertTrue(exchange.prepare(self.state, 'T-1', 2))

    def test_an_id_that_is_no_file_name_never_raises(self):
        for tid in ('T\x001', 'a/b', '..', '', 'T-1\n', None):
            got, _err = self.quiet(exchange.prepare, self.state, tid, 1)
            self.assertFalse(got, repr(tid))
        self.assertEqual(list(self.xch.iterdir()), [])

    def test_the_request_id_pattern_is_a_full_match(self):
        self.assertTrue(sup_mod._ID_RE.match('T-1'))
        self.assertFalse(sup_mod._ID_RE.match('T-1\n'))
        self.assertFalse(sup_mod._ID_RE.match('T-1\x00'))

    def test_removes_a_record_planted_for_the_generation_about_to_start(self):
        planted = self.record(gen=3)
        other = self.record(gen=2)
        exchange.prepare(self.state, 'T-1', 3)
        self.assertFalse(planted.exists())
        self.assertTrue(other.exists())
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 3),
                         {})

    def test_a_planted_link_is_removed_and_its_target_kept(self):
        target = self.root / 'outside' / 'secret'
        target.write_text(json.dumps({MSG: 'not yours'}))
        (self.xch / 'T-1').mkdir()
        (self.xch / 'T-1' / 'gen1-hook.json').symlink_to(target)
        exchange.prepare(self.state, 'T-1', 1)
        self.assertFalse((self.xch / 'T-1' / 'gen1-hook.json').is_symlink())
        self.assertTrue(target.exists())

    def test_a_linked_ticket_directory_is_refused(self):
        (self.xch / 'T-1').symlink_to(self.root / 'outside')
        (self.root / 'outside' / 'gen1-hook.json').write_text('{}')
        ready, err = self.quiet(exchange.prepare, self.state, 'T-1', 1)
        self.assertFalse(ready)
        self.assertIn('refused', err)
        self.assertTrue((self.root / 'outside' / 'gen1-hook.json').exists())

    def test_a_missing_or_unusable_root_never_raises(self):
        os.environ[cs.EXCHANGE_SETTING] = str(self.root / 'absent')
        ready, _ = self.quiet(exchange.prepare, self.state, 'T-1', 1)
        self.assertFalse(ready)
        os.environ[cs.EXCHANGE_SETTING] = 'relative'
        ready, _ = self.quiet(exchange.prepare, self.state, 'T-1', 1)
        self.assertFalse(ready)
        self.assertEqual(
            self.quiet(exchange.ingest_hook_record, self.state, 'T-1', 1)[0],
            {})
        self.quiet(exchange.write_stop_files, self.state, 'T-1')

    def test_a_name_that_is_not_a_ticket_id_makes_nothing(self):
        for bad in ('..', 'a/b', '.'):
            with self.subTest(tid=bad):
                ready, _ = self.quiet(exchange.prepare, self.state, bad, 1)
                self.assertFalse(ready)
        self.assertEqual(list(self.xch.iterdir()), [])


class StopFiles(_Sandbox):

    def test_short_names_in_the_tickets_directory(self):
        sup_mod._write_stop_files('T-1', str(self.state))
        sup_mod._write_stop_files('T-1', str(self.state))
        self.assertEqual(self.files(), ['xch/T-1/pinger-stop',
                                        'xch/T-1/watchdog-stop'])

    def test_the_path_is_the_resolvers(self):
        exchange.write_stop_files(self.state, 'T-1')
        for stop_type in exchange.STOP_TYPES:
            self.assertTrue(cs.path('stop-file', self.state, tid='T-1',
                                    stop_type=stop_type).exists())

    def test_a_link_at_the_name_is_not_followed(self):
        target = self.root / 'outside' / 'victim'
        (self.xch / 'T-1').mkdir()
        (self.xch / 'T-1' / 'pinger-stop').symlink_to(target)
        _, err = self.quiet(exchange.write_stop_files, self.state, 'T-1')
        self.assertFalse(target.exists())
        self.assertIn('refused', err)
        # The other one is still written.
        self.assertTrue((self.xch / 'T-1' / 'watchdog-stop').is_file())


class Ingest(_Sandbox):

    def accepted(self, tid='T-1', gen=2):
        return self.ctl / f'{tid}-gen{gen}-hook.accepted.json'

    def test_read_once_stored_under_another_name_and_removed(self):
        source = self.record(body=json.dumps(
            {MSG: 'a question', 'injected': {'approved': True}}))
        got = sup_mod._read_hook_capture(str(self.state), 'T-1', 2)
        self.assertEqual(got, {MSG: 'a question'})
        self.assertFalse(source.exists())
        copy = self.accepted()
        self.assertEqual(json.loads(copy.read_text()), {MSG: 'a question'})
        self.assertEqual(copy.stat().st_mode & 0o777, 0o600)
        self.assertNotEqual(copy.name, source.name)

    def test_a_second_ingest_returns_the_copy(self):
        self.record()
        first = exchange.ingest_hook_record(self.state, 'T-1', 2)
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         first)
        # Also when the ticket's directory is gone.
        (self.xch / 'T-1').rmdir()
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         first)

    def test_a_replayed_record_replaces_nothing_it_was_not_asked_for(self):
        self.record(gen=2)
        exchange.ingest_hook_record(self.state, 'T-1', 2)
        # A later write for an old generation is not read at the reap of
        # the next one.
        replay = self.record(gen=2, body=json.dumps({MSG: 'replayed'}))
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 3),
                         {})
        self.assertTrue(replay.exists())
        self.assertEqual(json.loads(self.accepted(gen=3).read_text()), {})
        self.assertEqual(json.loads(self.accepted(gen=2).read_text()),
                         {MSG: 'a question'})

    def test_first_wins_a_record_planted_after_the_ingest_is_not_read(self):
        self.record()
        first = exchange.ingest_hook_record(self.state, 'T-1', 2)
        planted = self.record(body=json.dumps({MSG: 'planted later'}))
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         first)
        self.assertFalse(planted.exists())
        self.assertEqual(json.loads(self.accepted().read_text()), first)

    def test_first_wins_also_when_the_first_ingest_found_nothing(self):
        # A worker that wrote no record: `{}` is stored as the mark, so a
        # record another worker plants afterwards is not taken for its own.
        (self.xch / 'T-1').mkdir()
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {})
        self.assertEqual(json.loads(self.accepted().read_text()), {})
        planted = self.record(body=json.dumps({MSG: 'planted later'}))
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {})
        self.assertFalse(planted.exists())

    def test_a_reused_generation_starts_clean(self):
        self.record()
        exchange.ingest_hook_record(self.state, 'T-1', 2)
        # The same generation number again (a lost generation count):
        # prepare removes fleetd's old copy, so the new worker's record is
        # read and the old text is not given to it.
        self.assertTrue(exchange.prepare(self.state, 'T-1', 2))
        self.assertFalse(self.accepted().exists())
        self.record(body=json.dumps({MSG: 'the new worker'}))
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {MSG: 'the new worker'})

    def test_an_old_copy_that_cannot_be_removed_is_reported(self):
        # The same generation number again, and fleetd's old copy stays (a
        # non-empty folder at its name): prepare says so in one line, with
        # and without `strict`, and the old text is not given to the new
        # worker.
        self.record()
        exchange.ingest_hook_record(self.state, 'T-1', 2)
        old = self.accepted()
        old.unlink()
        old.mkdir()
        (old / 'kept').write_text(json.dumps({MSG: 'a question'}))
        for strict in (False, True):
            worker_file._reported.clear()
            ready, err = self.quiet(
                lambda: exchange.prepare(self.state, 'T-1', 2, strict=strict))
            self.assertTrue(ready)
            self.assertIn('hook record copy refused', err)
            self.assertIn(str(old), err)
            self.assertEqual(err.count('\n'), 1, err)
        self.assertTrue((old / 'kept').exists())
        self.record(body=json.dumps({MSG: 'the new worker'}))
        self.assertNotEqual(
            exchange.ingest_hook_record(self.state, 'T-1', 2),
            {MSG: 'a question'})

    def test_a_refused_removal_of_the_old_copy_is_reported(self):
        self.record()
        exchange.ingest_hook_record(self.state, 'T-1', 2)
        refused = worker_file.Result(False, None, worker_file.ERROR)
        with mock.patch.object(worker_file, 'remove_path',
                               return_value=refused):
            ready, err = self.quiet(exchange.prepare, self.state, 'T-1', 2)
        self.assertTrue(ready)
        self.assertIn('hook record copy refused (error)', err)
        self.assertIn(str(self.accepted()), err)

    def test_an_error_while_the_old_files_go_is_reported(self):
        with mock.patch.object(worker_file, 'remove',
                               side_effect=PermissionError(13, 'no')):
            ready, err = self.quiet(exchange.prepare, self.state, 'T-1', 2)
        self.assertTrue(ready)
        self.assertIn("exchange directory refused (PermissionError): 'T-1'",
                      err)

    def test_a_copy_that_cannot_be_written_is_reported_and_keeps_the_file(self):
        source = self.record()
        failed = worker_file.Result(False, None, worker_file.ERROR)
        with mock.patch.object(worker_file, 'write_atomic_path',
                               return_value=failed):
            got, err = self.quiet(exchange.ingest_hook_record, self.state,
                                  'T-1', 2)
        self.assertEqual(got, {MSG: 'a question'})
        self.assertIn('hook record copy refused (error)', err)
        self.assertTrue(source.exists())
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {MSG: 'a question'})

    def test_only_this_tickets_directory_is_read(self):
        self.record(tid='T-2', gen=2)
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {})
        self.assertTrue((self.xch / 'T-2' / 'gen2-hook.json').exists())

    def test_the_message_is_cut_and_must_be_text(self):
        self.record(body=json.dumps({MSG: 'x' * 9000}))
        got = exchange.ingest_hook_record(self.state, 'T-1', 2)
        self.assertEqual(len(got[MSG]), exchange.MESSAGE_LIMIT)
        self.record(gen=3, body=json.dumps({MSG: ['not', 'text']}))
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 3),
                         {})
        self.assertEqual(json.loads(self.accepted(gen=3).read_text()), {})
        self.assertFalse((self.xch / 'T-1' / 'gen3-hook.json').exists())

    def test_nothing_there_is_nothing(self):
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {})
        (self.xch / 'T-1').mkdir()
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {})
        # The mark of the ingest, and nothing else.
        self.assertEqual(self.files(), ['ctl/T-1-gen2-hook.accepted.json'])
        self.assertEqual(json.loads(self.accepted().read_text()), {})

    def test_the_old_place_is_not_read(self):
        (self.ctl / 'T-1-gen2-hook.json').write_text(
            json.dumps({MSG: 'old place'}))
        (self.root / 'state' / 'T-1-gen2-hook.json').write_text(
            json.dumps({MSG: 'old place'}))
        self.assertEqual(exchange.ingest_hook_record(self.state, 'T-1', 2),
                         {})

    def _refused(self, plant, kept=None):
        (self.xch / 'T-1').mkdir(exist_ok=True)
        name = self.xch / 'T-1' / 'gen2-hook.json'
        plant(name)
        got, err = self.quiet(exchange.ingest_hook_record, self.state,
                              'T-1', 2)
        self.assertEqual(got, {})
        self.assertEqual(json.loads(self.accepted().read_text()), {})
        self.assertFalse(os.path.lexists(name))
        self.assertEqual(err.count('refused'), 1, err)
        if kept is not None:
            self.assertTrue(kept.exists())

    def test_a_link_is_removed_and_reported(self):
        target = self.root / 'outside' / 'secret'
        target.write_text(json.dumps({MSG: 'not yours'}))
        self._refused(lambda name: name.symlink_to(target), kept=target)

    def test_a_second_hard_link_is_read_with_a_warning(self):
        # No longer a refusal (the link count is a best-effort check): the
        # record is read as data, cut to the one field, and the exchange
        # name is removed. The other name keeps its file.
        target = self.root / 'outside' / 'secret'
        target.write_text(json.dumps({MSG: 'text', 'other': 'dropped'}))
        (self.xch / 'T-1').mkdir(exist_ok=True)
        name = self.xch / 'T-1' / 'gen2-hook.json'
        os.link(target, name)
        worker_file._reported.clear()
        worker_file._warned.clear()
        got, err = self.quiet(exchange.ingest_hook_record, self.state,
                              'T-1', 2)
        self.assertEqual(got, {MSG: 'text'})
        self.assertFalse(os.path.lexists(name))
        self.assertNotIn('refused', err)
        self.assertIn('second hard link', err)
        self.assertEqual(json.loads(target.read_text()),
                         {MSG: 'text', 'other': 'dropped'})

    def test_a_fifo_is_removed_and_does_not_block(self):
        self._refused(lambda name: os.mkfifo(name))

    def test_an_oversized_record_is_removed(self):
        with mock.patch.object(worker_file, 'ONE_SHOT_LIMIT', 64):
            self._refused(lambda name: name.write_text(
                json.dumps({MSG: 'x' * 200})))

    def test_a_malformed_record_is_removed(self):
        self._refused(lambda name: name.write_text('{not json'))

    def test_a_record_that_is_not_an_object_is_removed(self):
        self._refused(lambda name: name.write_text('["a list"]'))

    def test_a_linked_ticket_directory_is_not_read_or_emptied(self):
        outside = self.root / 'outside'
        (outside / 'gen2-hook.json').write_text(json.dumps({MSG: 'bait'}))
        (self.xch / 'T-1').symlink_to(outside)
        got, err = self.quiet(exchange.ingest_hook_record, self.state,
                              'T-1', 2)
        self.assertEqual(got, {})
        self.assertIn('refused', err)
        self.assertTrue((outside / 'gen2-hook.json').exists())
        self.assertEqual(json.loads(self.accepted().read_text()), {})

    def test_a_generation_that_is_not_a_number_never_raises(self):
        self.assertEqual(
            self.quiet(exchange.ingest_hook_record, self.state, 'T-1',
                       '../../x')[0], {})


class WorkerEnv(_Sandbox):

    def test_a_worker_gets_the_control_root_and_the_exchange_root(self):
        env = sup_mod._build_worker_env(
            ['claude'], 'T-1', 1, str(self.state), str(self.root / 'logs'),
            None, None, None)
        self.assertEqual(env['FLEET_STATE_DIR'], str(self.ctl))
        self.assertEqual(env[cs.EXCHANGE_SETTING], str(self.xch))

    def test_an_inherited_exchange_setting_never_passes_alone(self):
        from fleetd import worker_env
        env = worker_env.build_env(
            'worker', worker_env.MODE_INHERIT,
            {cs.EXCHANGE_SETTING: '/inherited', 'PATH': '/bin'}, {}, None)
        self.assertNotIn(cs.EXCHANGE_SETTING, env)

    def test_the_state_directory_is_the_control_root(self):
        self.assertEqual(sup_mod._resolve_state_dir(), self.ctl)
        os.environ[cs.CONTROL_SETTING] = 'relative'
        self.assertNotEqual(sup_mod._resolve_state_dir(), self.ctl)


if __name__ == '__main__':
    sys.exit(unittest.main())
