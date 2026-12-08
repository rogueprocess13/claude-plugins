"""Every place fleetd writes into a worker's directory, and reads a file a
worker wrote, with what a worker could plant there.

Run: python3 -m pytest fleet-controller/fleetd/tests/test_worker_file_sites.py -v

`test_worker_file.py` tests the hardened reader and writer on their own.
This file tests the call sites (control-state-split, spec "Control never
writes through a link in a worker zone" and "Worker-written files are read
through one hardened reader"). For each write site:

  - an ordinary file gets exactly the bytes a plain append gave it;
  - a symbolic link at the name: the link's target is unchanged, and the
    call returns as it did before (nothing is raised);
  - a second hard link at the name: the other file is unchanged.

For the read sites: a link, a FIFO (the call must not block), a file that
does not parse, and an output capture far larger than the tail window.

These rules apply with every setting unset.
"""
import contextlib
import io
import json
import os
import signal
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import gate_hold  # noqa: E402
from fleetd import log_dir as log_dir_mod  # noqa: E402
from fleetd import observer  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import phase_dispatch  # noqa: E402
from fleetd import pusher  # noqa: E402
from fleetd import supervisor as sup  # noqa: E402
from fleetd import worker_file  # noqa: E402

TID = 'TST-1'
VICTIM_TEXT = 'a control file a worker wants changed\n'


class _Alarm:
    def __init__(self, seconds=10):
        self.seconds = seconds

    def __enter__(self):
        def _late(signum, frame):
            raise AssertionError('the call blocked')
        self._old = signal.signal(signal.SIGALRM, _late)
        signal.alarm(self.seconds)

    def __exit__(self, *exc):
        signal.alarm(0)
        signal.signal(signal.SIGALRM, self._old)
        return False


class _Zone(unittest.TestCase):
    """One directory that is both the state dir and the log dir (the normal
    deployment), and a victim file outside it."""

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = Path(self._tmp.name)
        self.dir = base / 'logs'
        self.dir.mkdir()
        self.victim = base / 'victim'
        self.victim.write_text(VICTIM_TEXT)
        env = {k: v for k, v in os.environ.items()
               if k not in ('FLEET_PIPELINE_LOG_DIR', 'REPOS_ROOT',
                            'FLEET_CONTROL_STATE_DIR',
                            'FLEET_WORKER_EXCHANGE_DIR')}
        patcher = mock.patch.dict(os.environ, env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        worker_file._reported.clear()
        worker_file._warned.clear()
        self.log = self.dir / f'{TID}-pipeline.log'

    def quiet(self, call):
        """Run `call` with stderr captured; return (result, stderr)."""
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            result = call()
        return result, err.getvalue()


def _write_sites(case):
    """(label, file the site appends to, call) for each append site."""
    hb = case.dir / f'{TID}-heartbeat.log'
    runs = case.dir / 'runs.jsonl'
    finding = {'type': 't', 'severity': 'HIGH', 'gen': 1, 'fingerprint': 'f'}
    return [
        ('supervisor._append_pipeline_log_line', case.log,
         lambda: sup._append_pipeline_log_line(
             case.dir, TID, 'META', 'worker-exit', 'done', 'code=0')),
        ('supervisor._write_trace_context', case.log,
         lambda: sup._write_trace_context(str(case.log), {'run_id': 'r'})),
        ('supervisor._append_runs_event', runs,
         lambda: sup._append_runs_event(case.dir, {'kind': 'cost'})),
        ('phase_dispatch.phase_liveness_heartbeat', hb,
         lambda: phase_dispatch.phase_liveness_heartbeat(
             TID, 'implement', str(hb), os.getpid())),
        ('gate_hold._append', case.log,
         lambda: gate_hold._append(str(case.log), ['a|b|c|d|e'])),
        ('orchestration._append', case.log,
         lambda: orchestration._append(str(case.log), '|META|x|info|y')),
        ('pusher._pipeline_log_append', case.log,
         lambda: pusher._pipeline_log_append(
             case.dir, TID, 'META', 'board-projection', 'fail', 'm')),
        ('observer._append_observer_finding_log_line', case.log,
         lambda: observer._append_observer_finding_log_line(
             case.dir, TID, finding)),
    ]


class WriteSites(_Zone):
    def test_ordinary_file_is_appended_to(self):
        for label, target, call in _write_sites(self):
            with self.subTest(site=label):
                target.write_text('before\n')
                target.chmod(0o640)
                _, err = self.quiet(call)
                text = target.read_text()
                self.assertTrue(text.startswith('before\n'), text)
                self.assertEqual(text.count('\n'), 2, text)
                self.assertEqual(target.stat().st_mode & 0o777, 0o640)
                self.assertEqual(err, '')
                target.unlink()

    def test_absent_file_is_created(self):
        for label, target, call in _write_sites(self):
            with self.subTest(site=label):
                self.assertFalse(target.exists())
                self.quiet(call)
                self.assertEqual(target.read_text().count('\n'), 1)
                target.unlink()

    def test_symbolic_link_target_is_unchanged(self):
        for label, target, call in _write_sites(self):
            with self.subTest(site=label):
                worker_file._reported.clear()
                worker_file._warned.clear()
                os.symlink(self.victim, target)
                _, err = self.quiet(call)
                self.assertEqual(self.victim.read_text(), VICTIM_TEXT)
                self.assertEqual(len(err.splitlines()), 1, err)
                self.assertIn('refused (link)', err)
                target.unlink()

    def test_dangling_link_creates_no_file(self):
        made = Path(self._tmp.name) / 'made-through-a-link'
        for label, target, call in _write_sites(self):
            with self.subTest(site=label):
                os.symlink(made, target)
                self.quiet(call)
                self.assertFalse(made.exists())
                target.unlink()

    def test_second_hard_link_still_gets_the_line_with_one_warning(self):
        # A snapshot made with hard links (`cp -al`) must not cost fleetd's
        # own lines: the gate-stop marker and the worker-exit line are what
        # stop a loop.
        for label, target, call in _write_sites(self):
            with self.subTest(site=label):
                worker_file._reported.clear()
                worker_file._warned.clear()
                snapshot = Path(self._tmp.name) / 'snapshot-copy'
                target.write_text('before\n')
                os.link(target, snapshot)
                _, err = self.quiet(call)
                self.quiet(call)
                text = target.read_text()
                self.assertTrue(text.startswith('before\n'), text)
                self.assertGreaterEqual(text.count('\n'), 2, text)
                self.assertNotIn('refused', err)
                self.assertEqual(err.count('second hard link'), 1, err)
                target.unlink()
                snapshot.unlink()

    def test_hard_linked_pipeline_log_still_gets_the_gate_stop_marker(self):
        self.log.write_text('2026-01-01T00:00:00Z|META|schema|info|1\n')
        os.link(self.log, Path(self._tmp.name) / 'log-snapshot')
        self.quiet(lambda: gate_hold._append(
            str(self.log),
            ['2026-01-01T00:00:01Z|META|gate-stop|fail|TEST_CODE']))
        self.assertIn('|META|gate-stop|fail|TEST_CODE\n',
                      self.log.read_text())

    def test_fifo_does_not_block(self):
        for label, target, call in _write_sites(self):
            with self.subTest(site=label):
                os.mkfifo(target)
                with _Alarm():
                    self.quiet(call)
                target.unlink()

    def test_missing_directory_is_silent_as_before(self):
        gone = self.dir / 'gone'
        _, err = self.quiet(lambda: sup._append_pipeline_log_line(
            gone, TID, 'META', 'x', 'info', 'y'))
        self.assertEqual(err, '')
        _, err = self.quiet(lambda: sup._append_runs_event(gone, {'k': 1}))
        self.assertEqual(err, '')
        self.assertFalse(gone.exists())

    def test_heartbeat_reports_whether_the_line_was_written(self):
        hb = self.dir / f'{TID}-heartbeat.log'
        self.assertTrue(phase_dispatch.phase_liveness_heartbeat(
            TID, 'verify', str(hb), os.getpid()))
        hb.unlink()
        os.symlink(self.victim, hb)
        written, _ = self.quiet(lambda: phase_dispatch.phase_liveness_heartbeat(
            TID, 'verify', str(hb), os.getpid()))
        self.assertFalse(written)


class RunsLock(_Zone):
    def test_link_at_the_lock_name_skips_the_record(self):
        made = Path(self._tmp.name) / 'lock-target'
        os.symlink(made, self.dir / 'runs.jsonl.lock')
        _, err = self.quiet(
            lambda: sup._append_runs_event(self.dir, {'kind': 'cost'}))
        self.assertFalse(made.exists())
        self.assertFalse((self.dir / 'runs.jsonl').exists())
        self.assertIn('refused (link)', err)

    def test_link_to_an_existing_file_leaves_it_unchanged(self):
        os.symlink(self.victim, self.dir / 'runs.jsonl.lock')
        self.quiet(lambda: sup._append_runs_event(self.dir, {'kind': 'cost'}))
        self.assertEqual(self.victim.read_text(), VICTIM_TEXT)

    def test_ordinary_lock_and_record(self):
        sup._append_runs_event(self.dir, {'kind': 'cost', 'usd': 1.5})
        sup._append_runs_event(self.dir, {'kind': 'cost', 'usd': 2.5})
        rows = [json.loads(line) for line in
                (self.dir / 'runs.jsonl').read_text().splitlines()]
        self.assertEqual([row['usd'] for row in rows], [1.5, 2.5])
        self.assertEqual(
            (self.dir / 'runs.jsonl.lock').stat().st_mode & 0o777,
            0o644 & ~_umask())


def _umask():
    mask = os.umask(0)
    os.umask(mask)
    return mask


class TraceContext(_Zone):
    def test_nothing_is_appended_after_an_outcome(self):
        self.log.write_text('2026-01-01T00:00:00Z|META|outcome|done|Smooth\n')
        sup._write_trace_context(str(self.log), {'run_id': 'r'})
        self.assertEqual(self.log.read_text().count('\n'), 1)

    def test_outcome_at_the_end_of_a_log_larger_than_the_window(self):
        with mock.patch.object(worker_file, 'TAIL_WINDOW', 4096):
            filler = ''.join(
                f'2026-01-01T00:00:00Z|IMPLEMENT|x|info|line {n}\n'
                for n in range(2000))
            self.log.write_text(
                filler + '2026-01-01T00:00:01Z|META|outcome|done|Smooth\n')
            size = self.log.stat().st_size
            sup._write_trace_context(str(self.log), {'run_id': 'r'})
            self.assertEqual(self.log.stat().st_size, size)

    def test_log_that_is_not_utf8_does_not_raise(self):
        self.log.write_bytes(b'\xff\xfe broken\n')
        sup._write_trace_context(str(self.log), {'run_id': 'r'})
        self.assertIn(b'trace-context', self.log.read_bytes())


class Anchor(_Zone):
    def setUp(self):
        super().setUp()
        self.repos = Path(self._tmp.name) / 'repos'
        self.repos.mkdir()
        self.env = {'REPOS_ROOT': str(self.repos)}
        self.anchor = self.repos / '.ticket-auto' / 'log-dir'

    def test_written_once_with_the_mode_of_a_plain_create(self):
        self.assertEqual(log_dir_mod.write_anchor('/a/logs', env=self.env),
                         '/a/logs')
        self.assertEqual(self.anchor.read_text(), '/a/logs\n')
        self.assertEqual(self.anchor.stat().st_mode & 0o777,
                         0o666 & ~_umask())
        self.assertEqual(self.anchor.stat().st_nlink, 1)
        self.assertEqual(log_dir_mod.write_anchor('/b/logs', env=self.env),
                         '/a/logs')
        self.assertEqual([p.name for p in self.anchor.parent.iterdir()],
                         ['log-dir'])

    def test_link_at_the_anchor_name_is_never_written_through(self):
        self.anchor.parent.mkdir()
        made = Path(self._tmp.name) / 'anchor-target'
        os.symlink(made, self.anchor)
        self.assertIsNone(log_dir_mod.write_anchor('/a/logs', env=self.env))
        self.assertFalse(made.exists())
        self.assertTrue(self.anchor.is_symlink())

    def test_unusable_anchor_is_not_replaced(self):
        self.anchor.parent.mkdir()
        self.anchor.write_text('relative/dir\n')
        self.assertIsNone(log_dir_mod.write_anchor('/a/logs', env=self.env))
        self.assertEqual(self.anchor.read_text(), 'relative/dir\n')


class ManifestRead(_Zone):
    """Programme test T79: a manifest a worker replaced cannot block or
    crash the hold reconcile, and reads as "not confirmed"."""

    def setUp(self):
        super().setUp()
        self.lib = Path(self._tmp.name) / 'lib'
        self.lib.mkdir()
        self.manifest = self.dir / 'manifest.json'
        (self.lib / 'manifest-read.sh').write_text(
            'get_ticket_manifest_path() { printf "%s\\n" "'
            + str(self.manifest) + '"; }\n')

    def read(self):
        with _Alarm():
            return gate_hold._read_ticket_manifest(TID, lib_dir=self.lib)

    def test_ordinary_manifest(self):
        self.manifest.write_text(json.dumps({'stage': 'Ready'}))
        self.assertEqual(self.read(), {'stage': 'Ready'})

    def test_absent(self):
        worker_file._reported.clear()
        worker_file._warned.clear()
        got, err = self.quiet(self.read)
        self.assertIsNone(got)
        self.assertEqual(err, '')

    def test_hard_linked_manifest_still_reads(self):
        # A snapshot of the tickets directory made with hard links must not
        # turn every manifest read into "not confirmed".
        self.manifest.write_text(json.dumps({'stage': 'Ready'}))
        os.link(self.manifest, Path(self._tmp.name) / 'manifest-snapshot')
        worker_file._reported.clear()
        worker_file._warned.clear()
        got, err = self.quiet(self.read)
        self.quiet(self.read)
        self.assertEqual(got, {'stage': 'Ready'})
        self.assertEqual(err.count('second hard link'), 1, err)
        self.assertNotIn('refused', err)

    def test_a_refused_manifest_is_one_log_line(self):
        other = Path(self._tmp.name) / 'other.json'
        other.write_text(json.dumps({'stage': 'Done'}))
        os.symlink(other, self.manifest)
        worker_file._reported.clear()
        worker_file._warned.clear()
        _, err = self.quiet(lambda: (self.read(), self.read(), self.read()))
        self.assertEqual(err.splitlines(), [
            f'fleetd: manifest read refused (link): {self.manifest}'])
        self.manifest.unlink()
        self.manifest.write_text('{"stage": ')
        _, err = self.quiet(self.read)
        self.assertIn('manifest read refused (malformed)', err)

    def test_fifo_does_not_block_and_reads_as_none(self):
        os.mkfifo(self.manifest)
        self.assertIsNone(self.read())

    def test_link_is_not_followed(self):
        other = Path(self._tmp.name) / 'other.json'
        other.write_text(json.dumps({'stage': 'Done', 'approved': True}))
        os.symlink(other, self.manifest)
        self.assertIsNone(self.read())

    def test_malformed_wrong_type_and_oversized(self):
        self.manifest.write_text('{"stage": ')
        self.assertIsNone(self.read())
        self.manifest.write_text('["Ready"]')
        self.assertIsNone(self.read())
        self.manifest.write_text(
            json.dumps({'pad': 'x' * (worker_file.ONE_SHOT_LIMIT + 1)}))
        self.assertIsNone(self.read())

    def test_gate_pass_is_not_confirmed_through_a_fifo(self):
        os.mkfifo(self.manifest)
        with _Alarm():
            confirmed = gate_hold._manifest_confirms_gate_pass(
                TID, 'complex-ticket', '2026-01-01T00:00:00Z',
                str(self.log), lib_dir=self.lib)
        self.assertFalse(confirmed)


class HookRecordRead(_Zone):
    def path(self):
        return self.dir / f'{TID}-gen3-hook.json'

    def test_ordinary_record(self):
        self.path().write_text(json.dumps({'last_assistant_message': 'hi'}))
        self.assertEqual(sup._read_hook_capture(self.dir, TID, 3),
                         {'last_assistant_message': 'hi'})

    def test_a_refused_record_is_one_log_line_and_absent_is_none(self):
        worker_file._reported.clear()
        worker_file._warned.clear()
        _, err = self.quiet(lambda: sup._read_hook_capture(self.dir, TID, 3))
        self.assertEqual(err, '')
        os.symlink(self.victim, self.path())
        _, err = self.quiet(lambda: (sup._read_hook_capture(self.dir, TID, 3),
                                     sup._read_hook_capture(self.dir, TID, 3)))
        self.assertEqual(err.splitlines(), [
            f'fleetd: hook record read refused (link): {self.path()}'])

    def test_absent_link_fifo_list_and_garbage_read_as_empty(self):
        self.assertEqual(sup._read_hook_capture(self.dir, TID, 3), {})
        os.symlink(self.victim, self.path())
        self.assertEqual(sup._read_hook_capture(self.dir, TID, 3), {})
        self.path().unlink()
        os.mkfifo(self.path())
        with _Alarm():
            self.assertEqual(sup._read_hook_capture(self.dir, TID, 3), {})
        self.path().unlink()
        for text in ('[1]', '{"a": ', '"text"'):
            self.path().write_text(text)
            self.assertEqual(sup._read_hook_capture(self.dir, TID, 3), {})


class OutputCapture(_Zone):
    def setUp(self):
        super().setUp()
        self.capture = self.dir / f'{TID}-gen1.json'

    def test_json_envelope_is_read_as_before(self):
        self.capture.write_text(json.dumps(
            {'result': 'done text', 'total_cost_usd': 0.25}))
        self.assertEqual(phase_dispatch.worker_return_text(self.capture),
                         'done text')
        self.assertEqual(phase_dispatch.worker_cost_usd(self.capture), 0.25)

    def test_absent_and_empty(self):
        self.assertEqual(phase_dispatch.worker_return_text(self.capture), '')
        self.assertIsNone(phase_dispatch.worker_cost_usd(self.capture))
        self.capture.write_text('')
        self.assertEqual(phase_dispatch.worker_return_text(self.capture), '')
        self.assertEqual(phase_dispatch.worker_return_text(None), '')

    def test_link_and_fifo_read_as_nothing(self):
        other = Path(self._tmp.name) / 'other.json'
        other.write_text(json.dumps(
            {'result': 'forged', 'total_cost_usd': 9.0}))
        os.symlink(other, self.capture)
        self.assertEqual(phase_dispatch.worker_return_text(self.capture), '')
        self.assertIsNone(phase_dispatch.worker_cost_usd(self.capture))
        self.capture.unlink()
        os.mkfifo(self.capture)
        with _Alarm():
            self.assertEqual(
                phase_dispatch.worker_return_text(self.capture), '')
            self.assertIsNone(phase_dispatch.worker_cost_usd(self.capture))

    def test_single_line_envelope_larger_than_the_window_reads_as_before(self):
        # 9 MiB in one line, over the 8 MiB tail window: the tail alone is
        # not JSON, so the whole file is read. Same text and cost as a plain
        # read of the file gives.
        result = 'R' * (9 * 1024 * 1024)
        self.capture.write_text(json.dumps(
            {'type': 'result', 'result': result, 'total_cost_usd': 3.5}))
        self.assertGreater(self.capture.stat().st_size,
                           worker_file.TAIL_WINDOW)
        plain = json.loads(self.capture.read_text())
        worker_file._reported.clear()
        worker_file._warned.clear()
        text, err = self.quiet(
            lambda: phase_dispatch.worker_return_text(self.capture))
        self.assertEqual(text, plain['result'])
        self.assertEqual(phase_dispatch.worker_cost_usd(self.capture),
                         plain['total_cost_usd'])
        self.assertEqual(err, '')

    def test_single_line_envelope_over_the_capture_limit_is_one_line(self):
        self.capture.write_text(json.dumps({'result': 'x' * 5000}))
        worker_file._reported.clear()
        worker_file._warned.clear()
        with mock.patch.object(worker_file, 'TAIL_WINDOW', 1024), \
                mock.patch.object(worker_file, 'CAPTURE_LIMIT', 2048):
            got, err = self.quiet(lambda: (
                phase_dispatch.worker_return_text(self.capture),
                phase_dispatch.worker_cost_usd(self.capture)))
        self.assertEqual(got, ('', None))
        self.assertEqual(err.splitlines(), [
            f'fleetd: capture read refused (oversize): {self.capture}'])

    def test_bytes_that_are_not_utf8_do_not_raise(self):
        self.capture.write_bytes(b'\xff\xfe not json\n')
        self.assertIn('not json',
                      phase_dispatch.worker_return_text(self.capture))
        self.assertIsNone(phase_dispatch.worker_cost_usd(self.capture))

    def test_capture_far_larger_than_the_window_still_gives_the_result(self):
        """Spec "A very large append log": the result frame and the
        phase-result block are at the end of the capture."""
        block = ('PHASE_RESULT_START\nRESULT: PASS\nPHASE_RESULT_END')
        frames = [json.dumps({'type': 'assistant', 'n': n, 'pad': 'x' * 200})
                  for n in range(5000)]
        frames.append(json.dumps({'type': 'result', 'result': block,
                                  'total_cost_usd': 1.75}))
        frames.append(json.dumps({'type': 'hook_response'}))
        self.capture.write_text('\n'.join(frames) + '\n')
        with mock.patch.object(worker_file, 'TAIL_WINDOW', 8192):
            self.assertGreater(self.capture.stat().st_size, 100 * 8192)
            self.assertEqual(
                phase_dispatch.worker_return_text(self.capture), block)
            self.assertEqual(
                phase_dispatch.worker_cost_usd(self.capture), 1.75)

    def test_capture_within_the_window_is_read_whole(self):
        frames = [json.dumps({'type': 'assistant', 'n': n})
                  for n in range(50)]
        frames.append(json.dumps({'type': 'result', 'result': 'r'}))
        self.capture.write_text('\n'.join(frames))
        self.assertEqual(phase_dispatch.worker_return_text(self.capture), 'r')


if __name__ == '__main__':
    unittest.main()
