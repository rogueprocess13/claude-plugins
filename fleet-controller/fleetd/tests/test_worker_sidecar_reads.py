"""The store's sweep, the observer and the exporter on files a worker
planted (two-user-split, slice P3c): a link to control's file, a FIFO, a file
over the limit and a lone surrogate, each beside a good ticket that is still
read. One user: the plain reads, with the same result for good input.

Run: python3 -m pytest fleet-controller/fleetd/tests/test_worker_sidecar_reads.py -v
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

from fleetd import (  # noqa: E402
    observer, otel, post_dispatch, router_step, store, worker_file)

UID = os.getuid()
SECRET = '2026-01-01T00:00:00Z|META|secret|info|control text\n'
LINE = '2026-01-01T00:00:00Z|META|schema|info|1\n'
LINES = (LINE + '2026-01-01T00:00:01Z|META|run-id|info|'
         '{"run_id":"R%s"}\n')
SURROGATE = '\\ud800'


class Base(unittest.TestCase):
    two_users = True

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        top = Path(os.path.realpath(tmp.name))
        self.logs = top / 'zone' / 'logs'
        self.logs.mkdir(parents=True)
        for folder in (top / 'zone', self.logs):
            os.chmod(folder, 0o755)
        self.control = top / 'control'
        self.control.mkdir(mode=0o700)
        self.secret = self.control / 'secret'
        self.secret.write_text(SECRET * 3)
        patch = mock.patch.dict('os.environ', {'FLEET_LOG_READ_LIMIT_MB': '1'})
        patch.start()
        self.addCleanup(patch.stop)
        worker_file._limit_cache = None
        self.addCleanup(setattr, worker_file, '_limit_cache', None)
        for seen in (worker_file._reported, worker_file._warned,
                     worker_file._unreadable):
            seen.clear()
        if self.two_users:
            worker_file.zones_open([str(top / 'zone')], str(self.control),
                                   UID)
            self.addCleanup(worker_file.zones_close)
        old = signal.signal(signal.SIGALRM, self._late)
        self.addCleanup(signal.signal, signal.SIGALRM, old)
        signal.alarm(20)
        self.addCleanup(signal.alarm, 0)

    @staticmethod
    def _late(signum, frame):
        raise AssertionError('the read blocked')

    def quiet(self, call, *args):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            got = call(*args)
        return got, err.getvalue()

    def plants(self):
        """(name, function that puts the bad file at a path)."""
        def big(path):
            path.write_text(LINE * (2 * 1024 * 1024 // len(LINE)))
        return (('link', lambda path: path.symlink_to(self.secret)),
                ('fifo', os.mkfifo), ('folder', os.mkdir), ('oversize', big))


class StoreSweep(Base):

    def setUp(self):
        super().setUp()
        self.store = store.open_store(str(self.control))
        self.addCleanup(self.store.close)

    def lines(self, tid):
        return self.store.conn.execute(
            'SELECT count(*) FROM log_events WHERE tid=?', (tid,)
        ).fetchone()[0]

    def test_a_bad_file_stops_no_other_and_keeps_its_offset(self):
        bad, good = self.logs / 'T-1-pipeline.log', self.logs / 'T-2-pipeline.log'
        good.write_text('')
        for kind, plant in self.plants():
            with self.subTest(kind=kind):
                worker_file._reported.clear()
                self.store.conn.execute('DELETE FROM log_events')
                self.store.conn.execute('DELETE FROM ingest_state')
                bad.write_text(LINES % 1)
                self.quiet(self.store.ingest_workspace, self.logs)
                before = self.store._ingest_offset(bad)
                self.assertEqual(before[0], 2)
                bad.unlink()
                plant(bad)
                with good.open('a') as handle:
                    handle.write(LINE)
                counts, said = self.quiet(
                    self.store.ingest_workspace, self.logs)
                self.assertEqual(counts['files'], 1)
                self.assertEqual(self.store._ingest_offset(bad), before)
                self.assertEqual(self.lines('T-1'), 2)
                self.assertEqual(said.count('\n'), 1, said)
                (os.rmdir if kind == 'folder' else os.unlink)(bad)
                # The honest file is back: only its new line is read.
                bad.write_text(LINES % 1 + LINE)
                self.quiet(self.store.ingest_workspace, self.logs)
                self.assertEqual(self.lines('T-1'), 3)
                bad.unlink()

    def test_a_missing_file_keeps_its_offset(self):
        log = self.logs / 'T-1-pipeline.log'
        log.write_text(LINE)
        self.store.ingest_pipeline_log(log)
        before = self.store._ingest_offset(log)
        log.unlink()
        got, said = self.quiet(self.store.ingest_pipeline_log, log)
        self.assertEqual((got, said), (0, ''))
        self.assertEqual(self.store._ingest_offset(log), before)

    def test_findings_and_activity_are_refused_too(self):
        for name in ('T-1-activity.log', 'T-1-verify-findings.jsonl'):
            (self.logs / name).symlink_to(self.secret)
        (self.logs / 'T-2-activity.log').write_text(
            '2026-01-01T00:00:00Z|VERIFY|Bash\n')
        counts, said = self.quiet(self.store.ingest_workspace, self.logs)
        self.assertEqual((counts['files'], counts['activity']), (1, 1))
        self.assertEqual(said.count('\n'), 2, said)


class StoreBothModes(Base):
    two_users = False

    def test_a_shorter_file_is_read_again_and_the_rest_is_the_same(self):
        rows = []
        for two in (False, True):
            if two:
                worker_file.zones_open([str(self.logs)], str(self.control),
                                       UID)
                self.addCleanup(worker_file.zones_close)
            state = self.control / str(two)
            state.mkdir(mode=0o700)
            with store.open_store(str(state)) as held:
                log = self.logs / 'T-1-pipeline.log'
                got = []
                for text in (LINES % 1 + 'half', LINES % 1 + 'half|line|x|y|z\n',
                             LINE, LINE):
                    log.write_text(text)
                    got.append((held.ingest_pipeline_log(log),
                                held._ingest_offset(log)))
                rows.append((got, [tuple(r) for r in held.conn.execute(
                    'SELECT * FROM log_events')]))
        self.assertEqual(rows[0], rows[1])
        self.assertEqual(rows[0][0][2][1][0], 1)    # the reset


class Surrogates(Base):
    two_users = False

    def test_none_is_left_in_keys_or_values(self):
        got = worker_file.json_object(
            '{"a\\ud800":["\\udfff",{"b":"x\\uD83D\\uDE00"}],"n":1}')
        self.assertEqual(got, {'a�': ['�', {'b': 'x\U0001f600'}],
                               'n': 1})
        json.dumps(got, ensure_ascii=False).encode()
        path = self.logs / 'one.json'
        path.write_text('{"a":"\\ud800"}')
        self.assertEqual(worker_file.read_json_path(path).data,
                         {'a': '�'})

    def test_the_store_takes_the_row(self):
        path = self.logs / 'T-1-verify-findings.jsonl'
        path.write_text('{"tid":"T-1","phase":"V","fingerprint":"%s"}\n'
                        '{"tid":"T-2","phase":"V","fingerprint":"g"}\n'
                        % SURROGATE)
        with store.open_store(str(self.control)) as held:
            self.assertEqual(held.ingest_findings(path), 2)


def frame(**fields):
    return json.dumps(fields) + '\n'


RESULT = frame(type='result', subtype='success', is_error=False, result='x',
               permission_denials=[{'tool_name': 'Bash'}])


class Observe(Base):

    def setUp(self):
        super().setUp()
        self.obs = observer.Observer(observer.ObserverConfig(
            log_dir=str(self.logs),
            control_dir=str(self.control) if self.two_users else None))

    def findings(self, tid):
        path = self.logs / f'{tid}-verify-findings.jsonl'
        return path.read_text() if path.is_file() else ''

    def ticket(self, tid, run='R'):
        (self.logs / f'{tid}-pipeline.log').write_text(LINES % run)
        (self.logs / f'{tid}-verify-gen1.ndjson').write_text(RESULT)

    def test_a_surrogate_run_id_costs_no_finding(self):
        self.ticket('T-1', SURROGATE)
        self.ticket('T-2')
        _, said = self.quiet(self.obs.poll_once)
        for tid in ('T-1', 'T-2'):
            self.assertIn('PERMISSION_DENIED', self.findings(tid))
        self.assertEqual(said, '')

    def test_a_rule_that_fails_costs_its_own_finding(self):
        self.ticket('T-1')
        with mock.patch.object(observer, 'rule_degraded_session',
                               side_effect=TypeError('text of a worker'),
                               __name__='rule_degraded_session'):
            _, said = self.quiet(self.obs.poll_once)
        self.assertIn('PERMISSION_DENIED', self.findings('T-1'))
        self.assertIn('rule_degraded_session failed', said)
        self.assertNotIn('text of a worker', said)

    def test_a_bad_stream_or_log_stops_no_other(self):
        if not self.two_users:
            self.skipTest('one user: the plain read, as before')
        for kind, plant in self.plants():
            for name in ('T-1-verify-gen1.ndjson', 'T-1-pipeline.log'):
                with self.subTest(kind=kind, name=name):
                    for old in self.logs.iterdir():
                        (os.rmdir if old.is_dir() else os.unlink)(old)
                    self.setUp_observer()
                    self.ticket('T-1')
                    (self.logs / name).unlink()
                    plant(self.logs / name)
                    self.ticket('T-2')
                    self.quiet(self.obs.poll_once)
                    self.assertIn('PERMISSION_DENIED', self.findings('T-2'))
                    for path in self.logs.glob('T-1-verify-*.jsonl'):
                        self.assertNotIn('control text', path.read_text())

    def setUp_observer(self):
        self.obs = observer.Observer(self.obs.config)

    def test_a_long_stream_is_read_in_parts(self):
        stream = self.logs / 'T-1-verify-gen1.ndjson'
        stream.write_text(('{"type":"x"}' + ' ' * 1000 + '\n') * 2500)
        reader = observer.TailReader(str(stream))
        got = sum(len(reader.read_new_lines()) for _ in range(5))
        self.assertEqual((got, reader.offset),
                         (2500, stream.stat().st_size))

    def test_findings_behind_a_link_are_not_read(self):
        if not self.two_users:
            self.skipTest('one user: the plain read, as before')
        target = self.control / 'findings'
        target.write_text('{"fingerprint":"f"}\n')
        path = self.logs / 'T-1-verify-findings.jsonl'
        path.symlink_to(target)
        self.assertEqual(self.quiet(observer._read_findings, path)[0], {})
        path.unlink()
        path.write_text(target.read_text())
        self.assertIn('f', observer._read_findings(path))

    def test_contract_and_exit_record_come_from_controls_folder(self):
        if not self.two_users:
            self.skipTest('one folder')
        for folder, word in ((self.logs, 'worker'), (self.control, 'own')):
            (folder / 'T-1-verify-contract.json').write_text(
                json.dumps({'from': word}))
        with mock.patch.object(observer, 'evaluate_rules',
                               return_value=[]) as rules:
            self.ticket('T-1')
            self.obs.poll_once()
        self.assertEqual(rules.call_args[0][1], {'from': 'own'})
        stream = next(iter(self.obs.streams.values()))
        self.assertEqual(self.obs._exit_record_path(stream).parent,
                         self.control)


class ObserveOneUser(Observe):
    two_users = False


class Exporter(Base):

    def test_a_bad_log_gives_no_line_and_keeps_its_offset(self):
        log = self.logs / 'T-1-pipeline.log'
        for kind, plant in self.plants():
            with self.subTest(kind=kind):
                log.write_text(LINE)
                reader = otel.TailReader(str(log))
                self.assertEqual(len(reader.read_new_lines()), 1)
                log.unlink()
                plant(log)
                got, _ = self.quiet(reader.read_new_lines)
                self.assertEqual((got, reader.offset), ([], len(LINE)))
                (os.rmdir if kind == 'folder' else os.unlink)(log)

    def test_the_cost_index_follows_no_link(self):
        cost = ('{"kind":"cost","tid":"T-1","gen":1,"phase":"VERIFY",'
                '"usd":2}\n')
        target = self.control / 'runs'
        target.write_text(cost)
        runs = self.logs / 'runs.jsonl'
        exporter = otel.Exporter(otel.ExporterConfig.from_env(str(self.logs)),
                                 mock.Mock())
        runs.symlink_to(target)
        self.assertIsNone(
            self.quiet(exporter._cost_for, 'T-1', 1, 'VERIFY')[0])
        runs.unlink()
        runs.write_text(cost)
        os.utime(runs, (1, 1))
        self.assertEqual(exporter._cost_for('T-1', 1, 'VERIFY'), 2)

    def test_the_sidecar_takes_the_rules_from_the_deployment_file(self):
        with mock.patch.object(otel, '_open_zones',
                               return_value=False) as zones:
            self.assertEqual(
                otel.main(['--log-dir', str(self.logs), '--once'], '/x'), 2)
        zones.assert_called_once_with('/x', str(self.logs))


class Instructions(Base):

    def test_a_link_never_reaches_a_prompt(self):
        path = self.logs / 'T-1-plan-review-instructions.txt'
        path.write_text(' review it \n')
        self.assertEqual(router_step.read_instructions(str(path)), 'review it')
        for kind, plant in self.plants()[:3]:
            with self.subTest(kind=kind):
                path.rmdir() if path.is_dir() else path.unlink()
                plant(path)
                self.assertEqual(self.quiet(
                    router_step.read_instructions, str(path))[0], '')

    def test_log_once_looks_at_the_checked_log(self):
        log = self.logs / 'T-1-pipeline.log'
        log.write_text('')
        log.chmod(0o664)
        for _ in range(2):
            post_dispatch._log_once(str(log), 'info', 'one')
        self.assertEqual(log.read_text().count('|one'), 1)


class InstructionsRelative(Base):

    def test_a_relative_name_is_read_against_cwd(self):
        """The script names its file relative to the folder it ran in,
        which is not fleetd's own working directory."""
        (self.logs / 'rel.txt').write_text(' from the run folder \n')
        other = self.control / 'elsewhere'
        other.mkdir()
        (other / 'rel.txt').write_text('from the working directory\n')
        here = os.getcwd()
        self.addCleanup(os.chdir, here)
        os.chdir(other)
        self.assertEqual(
            router_step.read_instructions('rel.txt', cwd=str(self.logs)),
            'from the run folder')
        # An absolute name is not moved under cwd.
        self.assertEqual(
            router_step.read_instructions(str(other / 'rel.txt'),
                                          cwd=str(self.logs)),
            'from the working directory')
        # A name that is not under cwd is no text, whatever the working
        # directory holds under that name.
        (other / 'only-here.txt').write_text('x\n')
        self.assertEqual(self.quiet(
            router_step.read_instructions, 'only-here.txt',
            str(self.logs))[0], '')


class InstructionsRelativeOneUser(InstructionsRelative):
    two_users = False


if __name__ == '__main__':
    unittest.main()
