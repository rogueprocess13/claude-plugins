"""Lines a worker wrote that are valid JSON and of the wrong shape (P3c).

Each reader of worker-written JSON meets the same bad lines and must neither
raise nor lose the good line beside them; a pass over many tickets or files
must reach the ones after a bad one. The bad lines are made, not taken from a
run.
"""

import contextlib
import io
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from fleetd import (facts, gate_hold, observer, otel, phase_dispatch, pusher,
                    store, supervisor, worker_file)

ISO = '2026-01-01T00:00:00Z'
DEEP = '[' * 200000 + ']' * 200000
BAD = [
    b'[]', b'"x"', b'7', b'null', b'true', b'{bad', b'\xff\xfe',
    DEEP.encode(), b'{"data":[]}', b'{"data":{"reason":[]}}',
    b'{"tid":{}}', b'{"run_id":{},"gen":[]}', b'{"phase":[],"model":{}}',
    b'{"event":[],"seq":{}}', b'{"event":"gate-released","data":7}',
    b'{"kind":"cost","tid":{},"gen":[],"phase":{},"usd":1}',
    b'{"tid":"T-1","phase":"VERIFY","fingerprint":[]}',
    b'{"tid":"T-1","phase":"VERIFY","fingerprint":"a","gen":{},"count":[],'
    b'"type":[],"severity":{},"first_seen":7}',
    b'{"tid":"T-1","phase":"VERIFY","fingerprint":"\\ud800","gen":'
    + b'9' * 40 + b'}',
    b'{"type":[],"message":[]}', b'{"type":"assistant","message":7}',
    b'{"type":"assistant","message":{"id":[],"usage":{"input_tokens":[]},'
    b'"content":[{"type":"tool_use","name":[],"id":{},"input":7}]}}',
    b'{"type":"user","message":{"content":[{"type":"tool_result",'
    b'"tool_use_id":[],"content":[{"type":"text","text":7}]}]}}',
    b'{"type":"system","subtype":"init","mcp_servers":["x",{"name":[],'
    b'"status":[]}],"tools":7}',
    b'{"type":"result","result":[],"permission_denials":7,'
    b'"total_cost_usd":1e999}',
    b'{"claimed_verdict":[],"parse_status":{},"phase":[],'
    b'"criteria_met":1e999,"attempt":' + b'9' * 40 + b'}',
    b'{"claimed_verdict":"PASS","parse_status":"ok","evidence":"\\ud800"}',
    b'{"direction":[]}', b'{"confidence_actual":[]}', b'{"skills":[]}',
]


def meta(step, payload, status='info'):
    return f'{ISO}|META|{step}|{status}|'.encode() + payload + b'\n'


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        patch = mock.patch.dict('os.environ', {
            'FLEET_PIPELINE_LOG_DIR': str(self.dir)})
        patch.start()
        self.addCleanup(patch.stop)

    def write(self, name, *chunks):
        path = self.dir / name
        path.write_bytes(b''.join(chunks))
        return path

    def each(self):
        for bad in BAD:
            print('bad line:', bad[:70])    # pytest shows it on a failure
            yield bad


class TestReaders(Base):
    def test_gate_hold(self):
        held = (b'{"seq":1,"event":"gate-held","data":'
                b'{"reason":"complex-ticket"}}\n')
        for bad in self.each():
            self.write('T-1-outbox.jsonl', held, bad + b'\n')
            got = supervisor._find_unreleased_gate_hold(str(self.dir), 'T-1')
            if b'gate-released' in bad:
                self.assertIsNone(got)
            else:
                self.assertEqual(got['data']['reason'], 'complex-ticket')

    def test_a_hold_with_no_usable_reason_is_a_hold(self):
        for data in (b'[1]', b'7', b'"x"', b'{"reason":[]}',
                     b'{"reason":{}}', b'{"reason":7}'):
            with self.subTest(data=data):
                self.write('T-1-outbox.jsonl',
                           b'{"seq":1,"event":"gate-held","data":' + data
                           + b'}\n')
                got = supervisor._find_unreleased_gate_hold(
                    str(self.dir), 'T-1')
                if data == b'"x"':
                    self.assertIsNone(got)    # a reason, not an approval's
                else:
                    self.assertEqual(got['data'], {'reason': ''})

    def test_other_reasons_and_none_are_ignored_as_before(self):
        for data in (b'{}', b'null', b'{"reason":"linear-fetch"}'):
            self.write('T-1-outbox.jsonl',
                       b'{"seq":1,"event":"gate-held","data":' + data + b'}\n')
            self.assertIsNone(supervisor._find_unreleased_gate_hold(
                str(self.dir), 'T-1'))

    def test_run_ids_and_the_cost_record(self):
        good = meta('run-id', b'{"run_id":"R-1","gen":3}')
        for bad in self.each():
            log = self.write('T-1-pipeline.log', good, meta('run-id', bad))
            got = supervisor._last_run_id_for_generation(
                str(self.dir), 'T-1', 3)
            self.assertIn(got, (None, 'R-1'))
            self.write('runs.jsonl')
            supervisor._record_cost_event(str(self.dir), 'T-1', 3, 'VERIFY',
                                          0.5)
            self.assertEqual(json.loads(
                (self.dir / 'runs.jsonl').read_text())['usd'], 0.5)
            lines = log.read_text(errors='replace').splitlines()
            self.assertEqual(observer._last_run_id(lines), 'R-1')
        self.write('T-1-pipeline.log', good)
        self.assertEqual(supervisor._last_run_id_for_generation(
            str(self.dir), 'T-1', 3), 'R-1')

    def test_a_cost_record_never_stops_a_reap(self):
        with mock.patch.object(supervisor, '_append_runs_event',
                               side_effect=RuntimeError('x')), \
                contextlib.redirect_stderr(io.StringIO()) as err:
            supervisor._record_cost_event(str(self.dir), 'T-1', 3, '', 0.5)
        self.assertIn('cost not recorded', err.getvalue())

    def test_the_other_supervisor_readers(self):
        for bad in self.each():
            self.write('T-1-pipeline.log', meta('planner-feedback', bad),
                       meta('human-hold', bad, 'waiting'))
            supervisor._read_confidence_actual(
                self.dir / 'T-1-pipeline.log')
            supervisor._find_unreleased_human_hold(str(self.dir), 'T-1')
            runs = self.write('runs.jsonl', bad + b'\n',
                              b'{"kind":"run","tid":"T-2","pr":'
                              b'{"pr":2,"repo":"o/r"}}\n')
            self.assertEqual(supervisor._merge_poll_control_pairs(
                runs, self.dir / 'none'), [('T-2', 'o/r', 2)])
        for text in ([], {}, 7, True):
            self.assertEqual(supervisor._worker_exit_diagnostic_tail(
                {'last_assistant_message': text}, self.dir / 'none.json'), '')

    def test_phase_result(self):
        for bad in self.each():
            line = meta('phase-result', bad).decode('utf-8', 'replace')
            claim = line.rstrip('\n')
            phase_dispatch.classify_phase('VERIFY', [claim])
            phase_dispatch.missing_phase_result('VERIFY', [claim])
            phase_dispatch.verifier_overrides('VERIFY', [
                claim.replace('phase-result', 'claim-delta')])
            facts.pr_pairs([claim.replace('phase-result', 'pr-created')])
            out = self.write('T-1-gen1.json', bad)
            phase_dispatch.worker_return_text(str(out))
            self.assertIsNone(phase_dispatch.worker_cost_usd(str(out)))

    def test_outbox(self):
        for bad in self.each():
            self.write('T-1-outbox.jsonl', bad + b'\n',
                       b'{"seq":4,"event":"x"}\n')
            self.assertEqual(pusher._outbox_tail_seq(self.dir, 'T-1'), 4)
            self.assertEqual(
                [e['seq'] for e in pusher._read_outbox_entries(
                    self.dir, 'T-1', 0)], [4])
        for event in ('a\0b', '\ud800'):
            self.assertFalse(pusher._driver_apply(
                None, '/bin/true', 'T-1', event, 1, {}))

    def test_otel(self):
        for bad in self.each():
            text = bad.decode('utf-8', 'replace')
            t = otel.TicketTranslator('T-1')
            for step in ('run-id', 'model', 'version', 'trace-context'):
                t.feed(f'{ISO}|META|{step}|info|{text}')
            t.feed(f'{ISO}|META|run-id|info|{{"run_id":"R-1","gen":2}}')
            t.identity_attributes(phase='VERIFY', step='x')
            t.tags()
            self.assertEqual((t.run_id, t.generation), ('R-1', 2))
            self.write('runs.jsonl', bad + b'\n',
                       b'{"kind":"cost","tid":"T-1","gen":2,'
                       b'"phase":"VERIFY","usd":1.5}\n')
            exporter = otel.Exporter(
                otel.ExporterConfig.from_env(str(self.dir)), mock.Mock())
            self.assertEqual(exporter._cost_for('T-1', 2, 'VERIFY'), 1.5)

    def test_observer(self):
        for bad in self.each():
            name = 'T-1-verify-gen1.ndjson'
            self.write(name, bad + b'\n')
            self.write('T-2-verify-gen1.ndjson',
                       b'{"type":"result","result":"x"}\n')
            self.write('T-1-pipeline.log', meta('phase-result', bad),
                       meta('run-id', bad))
            path = self.write('T-1-verify-findings.jsonl', bad + b'\n',
                              b'{"fingerprint":"f","count":[]}\n')
            self.assertEqual(observer._read_findings(path)['f']['count'], 1)
            watcher = observer.Observer(observer.ObserverConfig(
                log_dir=str(self.dir), cost_warn_usd=1.0))
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                watcher.poll_once()
            self.assertEqual(err.getvalue(), '')
            second = watcher.streams[str(self.dir / 'T-2-verify-gen1.ndjson')]
            self.assertIsNotNone(second.translator.finalized_at)

    def test_a_manifest_stage_of_any_type(self):
        for stage in ([], {}, 7, None):
            manifest = {'stage': stage, 'last_approval': {
                'provenance': 'human', 'at': ISO}}
            self.assertFalse(gate_hold._manifest_confirms_gate_pass(
                'T-1', 'x', ISO, 'log', manifest=manifest))


class TestStore(Base):
    def setUp(self):
        super().setUp()
        self.state = tempfile.TemporaryDirectory()
        self.addCleanup(self.state.cleanup)
        self.store = store.open_store(self.state.name)
        self.addCleanup(self.store.close)

    def rows(self, table):
        return self.store.conn.execute(
            f'SELECT tid FROM {table} ORDER BY tid').fetchall()

    def test_each_bad_line_beside_a_good_one(self):
        good = (b'{"tid":"T-9","phase":"VERIFY","fingerprint":"g","gen":2,'
                b'"count":3,"type":"t"}\n')
        for bad in self.each():
            path = self.write('T-1-verify-findings.jsonl', bad + b'\n', good)
            self.store.ingest_findings(path)
            log = self.write('T-1-pipeline.log', meta('phase-result', bad))
            self.store.conn.execute('DELETE FROM ingest_state')
            self.assertEqual(self.store.ingest_workspace(self.dir)['files'], 2)
            self.assertTrue(log.exists())
            row = self.store.conn.execute(
                "SELECT gen, count, type FROM findings WHERE tid='T-9'"
            ).fetchone()
            self.assertEqual(tuple(row), (2, 3, 't'))

    def test_one_file_that_fails_stops_no_other(self):
        for tid in ('T-1', 'T-2', 'T-3'):
            self.write(f'{tid}-pipeline.log', meta('schema', b'1'))
        real = self.store.ingest_pipeline_log

        def ingest(path, tid=None):
            if path.name.startswith('T-2'):
                self.store.conn.execute(
                    "INSERT INTO log_events (tid, line_no, iso) "
                    "VALUES ('T-2', 1, 'half')")
                raise TypeError('secret text')
            return real(path, tid)

        err = io.StringIO()
        with mock.patch.object(self.store, 'ingest_pipeline_log', ingest), \
                contextlib.redirect_stderr(err):
            counts = self.store.ingest_workspace(self.dir)
        self.assertEqual(counts['files'], 2)
        self.assertEqual([r[0] for r in self.rows('log_events')],
                         ['T-1', 'T-3'])
        self.assertEqual(err.getvalue().count('\n'), 1)
        self.assertIn('T-2-pipeline.log', err.getvalue())
        self.assertNotIn('secret', err.getvalue())

    def test_a_broken_store_is_still_an_error(self):
        self.write('T-1-pipeline.log', meta('schema', b'1'))
        for exc in (sqlite3.OperationalError('locked'),
                    sqlite3.DatabaseError('malformed')):
            with mock.patch.object(self.store, 'ingest_pipeline_log',
                                   side_effect=exc):
                with self.assertRaises(sqlite3.DatabaseError):
                    self.store.ingest_workspace(self.dir)

    def test_two_users_the_findings_are_read_through_the_hardened_reader(self):
        path = self.write('T-1-verify-findings.jsonl', b'')
        with mock.patch.object(worker_file, 'zones_active',
                               return_value=True), \
                mock.patch.object(worker_file, 'log_lines', return_value=[
                    '{"tid":"T-1","phase":"V","fingerprint":"f"}']) as read:
            self.assertEqual(self.store.ingest_findings(path), 1)
            self.assertIn('f', observer._read_findings(path))
        self.assertEqual(read.call_count, 2)


class TestIntakePasses(Base):
    """A bad ticket first (T-1), a good one after it (T-2)."""

    def setUp(self):
        super().setUp()
        for target in ((gate_hold, 'post_gate_hold_comment'),
                       (gate_hold, 'post_human_hold_comment'),
                       (supervisor, '_notify_gate_held'),
                       (supervisor, '_notify_hold')):
            patch = mock.patch.object(*target)
            patch.start()
            self.addCleanup(patch.stop)
        self.sup = supervisor.Supervisor(
            state_dir=str(self.dir), pidfile=str(self.dir / 'pid'),
            spawn_enabled=False)

    def held(self):
        st = store.open_store(str(self.dir))
        try:
            return {r['tid']: (r['hold_kind'], r['hold_reason'])
                    for r in map(dict, st.held_tickets())}
        finally:
            st.close()

    def tickets(self, line):
        for tid in ('T-1', 'T-2'):
            self.write(f'{tid}-pipeline.log', meta('schema', b'1'), line)

    def test_gate(self):
        self.tickets(b'')
        self.write('T-1-outbox.jsonl', *(b + b'\n' for b in BAD),
                   b'{"seq":1,"event":"gate-held","data":{"reason":[]}}\n')
        self.write('T-2-outbox.jsonl', b'{"seq":1,"event":"gate-held",'
                   b'"data":{"reason":"manual-mode"}}\n')
        self.sup._gate_hold_intake_pass()
        self.assertEqual(self.held(), {'T-1': ('gate', ''),
                                       'T-2': ('gate', 'manual-mode')})

    def test_human(self):
        self.tickets(b'')
        self.write('T-1-pipeline.log', meta('human-hold', (
            b'{"parse_status":"ok","reason":[],"blocks":{},'
            b'"questions":7}'), 'waiting'))
        self.write('T-2-pipeline.log', meta('human-hold', (
            b'{"parse_status":"ok","reason":"R","questions":[]}'), 'waiting'))
        self.sup._human_hold_intake_pass()
        self.assertEqual(self.held(), {'T-1': ('human', ''),
                                       'T-2': ('human', 'R')})

    def test_an_error_is_for_one_ticket_and_releases_nothing(self):
        self.tickets(b'')
        self.write('T-2-outbox.jsonl', b'{"seq":1,"event":"gate-held",'
                   b'"data":{"reason":"manual-mode"}}\n')
        self.write('T-2-pipeline.log', meta('human-hold', (
            b'{"parse_status":"ok","reason":"R","questions":[]}'), 'waiting'))
        for kind, finder in (('gate', '_find_unreleased_gate_hold'),
                             ('human', '_find_unreleased_human_hold')):
            real = getattr(supervisor, finder)

            def find(state_dir, tid, real=real):
                if tid == 'T-1':
                    raise TypeError('secret text')
                return real(state_dir, tid)

            st = store.open_store(str(self.dir))
            for tid in self.held():
                st.conn.execute('UPDATE tickets SET held = 0 WHERE tid = ?',
                                (tid,))
            st.conn.commit()
            st.close()
            err = io.StringIO()
            with mock.patch.object(supervisor, finder, find), \
                    contextlib.redirect_stderr(err):
                getattr(self.sup, f'_{kind}_hold_intake_pass')()
            self.assertEqual(list(self.held()), ['T-2'])
            self.assertEqual(err.getvalue().count('T-1'), 1)
            self.assertNotIn('secret', err.getvalue())


if __name__ == '__main__':
    unittest.main()
