"""The decision interface (control-enforcement, slice E4): a managed
supervisor behind the real server on a Unix socket, asked the way the
dashboard asks it. No worker is forked, nothing leaves the machine.

`docs/decision-interface.md` is the contract; its example file is tested in
`test_decision_contract.py`.
"""

import contextlib
import errno
import hashlib
import http.client
import io
import json
import os
import shutil
import socket
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent.parent))
sys.path.insert(0, str(HERE))

import _managed as m  # noqa: E402
import test_enforce_approvals as ea  # noqa: E402
import test_enforce_questions as eq  # noqa: E402
from fleetd import content_id as cid  # noqa: E402
from fleetd import decision_http as dh  # noqa: E402
from fleetd import decisions as dc  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import listen  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests.test_listen import _UnixConnection  # noqa: E402
from fleetd.tests.test_supervisor import _find_free_port  # noqa: E402

TID = m.TID
SECRET = 'ghp_' + 'a1B2' * 9
REF = 'click-1'


class Page:
    """What the dashboard's server does: the token, the socket, JSON."""

    def __init__(self, case, sup, unix=True):
        self.case = case
        folder = tempfile.mkdtemp()
        case.addCleanup(shutil.rmtree, folder, ignore_errors=True)
        self.path = f'{folder}/s'
        self.port = None if unix else _find_free_port()
        for name in ('supervisor', 'supervisor_state', 'control_token'):
            case.addCleanup(setattr, sup_mod.HealthHandler, name,
                            getattr(sup_mod.HealthHandler, name))
        self.server = sup_mod.HealthServer(
            port=self.port or 0,
            listen=listen.Listen(listen.UNIX, self.path, '')
            if unix else None)
        self.server.start(sup)
        case.addCleanup(self.server.shutdown)
        self.token = sup_mod.HealthHandler.control_token
        dh._refused_told.update(at=None, count=0)

    def raw(self, method, url, body=None, headers=None):
        conn = (_UnixConnection(self.path) if self.port is None else
                http.client.HTTPConnection('127.0.0.1', self.port, timeout=9))
        with contextlib.closing(conn):
            conn.request(method, url, body=body, headers=headers or {})
            got = conn.getresponse()
            return got.status, got.read()

    def get(self, url):
        status, data = self.raw('GET', url,
                                headers={'X-Fleetd-Token': self.token})
        return status, json.loads(data)

    def post(self, url, body, **headers):
        data = body if isinstance(body, (bytes, str)) else json.dumps(body)
        status, data = self.raw('POST', url, data, {
            'X-Fleetd-Token': self.token,
            'Content-Type': 'application/json', **headers})
        return status, json.loads(data)

    # ── a person at the page ───────────────────────────────────────────────

    def open(self, type_='plan-approval'):
        """The open request of a type, whole, every text checked against its
        hash as the document says."""
        _, found = self.get('/decisions')
        (row,) = [r for r in found['requests'] if r['type'] == type_]
        status, shown = self.get(f'/decisions/{row["request"]}')
        self.case.assertEqual(status, 200, shown)
        for part in shown.get('parts', []):
            if part.get('exact'):
                data = part['text'].encode()
                self.case.assertEqual(
                    (len(data), hashlib.sha256(data).hexdigest()),
                    (part['size'], part['sha256']))
        return shown

    def click(self, shown, answer, text=None, **more):
        body = {'answer': answer, 'content_id': shown['content_id'],
                'snapshot_sha256': shown['snapshot_sha256'],
                'auth': 'session', **more}
        if text is not None:
            body['text'] = text
        return self.post(f'/decisions/{shown["request"]}', body)

    def withdraw(self, text='Stop.', ref=REF, **more):
        return self.post('/decisions', {
            'ticket': TID, 'answer': 'reject', 'text': text,
            'client_ref': ref, 'auth': 'session', **more})


class _Case(ea._Case):

    def page(self, h, **kwargs):
        return Page(self, h.sup, **kwargs)

    def decisions(self, h):
        return [r for r in h.records() if r['kind'] == 'decision']

    def refused(self, got, status, code, recorded=False):
        self.assertEqual((got[0], got[1].get('code'),
                          got[1].get('recorded', 'absent')),
                         (status, code, recorded), got)
        self.assertTrue(got[1]['message'])

    def plan_held(self, **kwargs):
        h = self.held(**kwargs)
        return h, self.page(h)


class WhoMayDecide(_Case):

    PATHS = (('GET', '/decisions'), ('GET', '/decisions/' + 'a' * 32),
             ('POST', '/decisions'), ('POST', '/decisions/' + 'a' * 32),
             ('POST', '/resume'), ('GET', '/resume'), ('HEAD', '/decisions'))

    def test_the_paths_do_not_exist_when_not_managed(self):
        for deployment in (m.TWO_USER, m.BAD):
            with self.subTest(deployment):
                h = self.harness(deployment=deployment)
                page = self.page(h)
                for method, path in self.PATHS:
                    for headers in ({}, {'X-Fleetd-Token': page.token}):
                        got = page.raw(method, path, headers=headers)
                        self.assertEqual(got, page.raw(
                            method, '/nowhere', headers=headers))
                        self.assertEqual(got[0], 404)
                self.assertNotIn('managed', page.get('/health')[1])

    def test_managed_they_do_and_nothing_beside_them(self):
        h = self.harness()
        page = self.page(h)
        self.assertIs(page.get('/health')[1]['managed'], True)
        for path in ('/decision', '/decisionsx', '/resume/x'):
            self.assertEqual(page.raw('GET', path), page.raw('GET', '/no'))

    def test_without_the_token_nothing_is_read_or_written(self):
        """T19."""
        h, page = self.plan_held()
        shown = page.open()
        before = h.records()
        json_ = {'Content-Type': 'application/json'}
        token = {'X-Fleetd-Token': page.token}
        for code, status, headers in (
                ('TOKEN_INVALID', 401, json_),
                ('TOKEN_INVALID', 401, {**json_, 'X-Fleetd-Token': 'guess'}),
                ('TOKEN_INVALID', 401, {
                    **json_, 'X-Fleetd-Token': page.token[:-1]}),
                ('CROSS_ORIGIN', 403, {
                    **json_, **token, 'Origin': 'http://127.0.0.1'}),
                ('CONTENT_TYPE', 415, token)):
            for path, body in (
                    (f'/decisions/{shown["request"]}', {
                        'answer': 'approve', 'auth': 'session',
                        'content_id': shown['content_id'],
                        'snapshot_sha256': shown['snapshot_sha256']}),
                    ('/decisions', {
                        'ticket': TID, 'answer': 'reject', 'text': 'x',
                        'client_ref': 'r', 'auth': 'session'}),
                    ('/resume', {'epic_id': 'INIT-1'})):
                with self.subTest(code=code, path=path):
                    err = io.StringIO()
                    dh._refused_told.update(at=None, count=0)
                    with contextlib.redirect_stderr(err):
                        got, data = page.raw('POST', path, json.dumps(body),
                                             headers)
                    self.refused((got, json.loads(data)), status, code)
                    if code != 'CONTENT_TYPE':
                        self.assertIn(code, err.getvalue())
                    self.assertNotIn(page.token, err.getvalue())
        for path in ('/decisions', f'/decisions/{shown["request"]}'):
            status, data = page.raw('GET', path)
            self.assertEqual((status, set(json.loads(data))),
                             (401, {'code', 'message'}))
        self.assertEqual(h.records(), before)

    def test_a_tcp_port_is_no_place_to_decide(self):
        h = self.held()
        page = self.page(h, unix=False)
        self.refused(page.withdraw(), 403, 'SOCKET_ONLY')
        self.assertEqual(page.get('/decisions')[0], 403)
        self.assertEqual(self.decisions(h), [])

    def test_the_route_says_who_decides(self):
        h, page = self.plan_held()
        shown = page.open()
        for auth in (None, 'customer', 'Session', True, ['session']):
            self.refused(page.click(shown, 'approve', auth=auth), 403,
                         'NOT_AUTHORISED')
            self.refused(page.withdraw(auth=auth), 403, 'NOT_AUTHORISED')
        self.assertEqual(self.decisions(h), [])
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            status, got = page.click(shown, 'approve', channel='terminal',
                                     operator={'id': 'me', 'team': None})
        self.assertEqual(status, 200, got)
        self.assertIn("'channel'", err.getvalue())
        self.assertIn("'operator'", err.getvalue())
        (record,) = self.decisions(h)
        self.assertEqual(
            (record['channel'], record['operator'], record['ext'],
             record['assurance']),
            ('dashboard', {'id': 'dashboard', 'team': 'local'},
             {'auth': 'session'}, 'enforced'))

    def test_only_three_types(self):
        for type_ in ('plan-approval', 'open-question-answer',
                      'directive-change'):
            self.assertTrue(dh.authorise(dh.OPERATOR, 'dashboard', type_, ''))
            self.assertFalse(dh.authorise(dh.OPERATOR, 'terminal', type_, ''))
            self.assertFalse(dh.authorise({'id': 'x', 'team': 'local'},
                                          'dashboard', type_, ''))
        for type_ in ('regression-risk', 'phase-spawn', None):
            self.assertFalse(dh.authorise(dh.OPERATOR, 'dashboard', type_,
                                          ''))

    def test_the_shape_of_a_body(self):
        h, page = self.plan_held()
        shown = page.open()
        url = f'/decisions/{shown["request"]}'
        good = {'answer': 'approve', 'content_id': shown['content_id'],
                'snapshot_sha256': shown['snapshot_sha256'],
                'auth': 'session'}
        bad = [b'', b'[]', b'null', b'{', b'{"a": NaN', b'\xff\xfe',
               b'[' * 60000,
               json.dumps(good)[:-1] + ', "auth": "session"}']
        bad += [{**good, **more} for more in (
            {'answer': None}, {'answer': 1}, {'answer': ['approve']},
            {'content_id': None}, {'content_id': 'x'},
            {'content_id': shown['content_id'] + '\n'},
            {'snapshot_sha256': 5}, {'snapshot_sha256': 'x'},
            {'client_ref': ''}, {'client_ref': 'a' * 129},
            {'client_ref': 'a b'}, {'client_ref': 7}, {'txt': 'lost'},
            {'change': 'x'})]
        for body in bad:
            with self.subTest(body):
                self.refused(page.post(url, body), 400, 'BODY_INVALID')
        for text in ('x' * 4001, 'a\x00b', 'a\x1b[1m', '\x85', 5, ['a'],
                     '\ud800'):
            with self.subTest(text):
                self.refused(page.click(shown, 'reject', text), 400,
                             'TEXT_INVALID')
        self.refused(page.post(url, {**good, 'text': 'x' * 900000}), 413,
                     'BODY_TOO_LARGE')
        for text in (None, '', ' \n\t'):
            self.refused(page.click(shown, 'reject', text), 400,
                         'TEXT_NEEDED')
        self.assertEqual(self.decisions(h), [])
        # As long as a text may be, in the widest characters there are.
        self.assertEqual(page.click(shown, 'reject', '\U0001f600' * 4000)[0],
                         200)

    def test_a_body_that_never_comes(self):
        """The one thread of the server is free again after its time."""
        h, page = self.plan_held()
        with mock.patch.object(sup_mod.HealthHandler, 'timeout', 0.3):
            with contextlib.closing(socket.socket(socket.AF_UNIX)) as sock:
                sock.connect(page.path)
                sock.sendall((f'POST /decisions HTTP/1.0\r\nX-Fleetd-Token: '
                              f'{page.token}\r\nContent-Type: '
                              f'application/json\r\nContent-Length: 50\r\n'
                              f'\r\n').encode())
                begun = time.monotonic()
                self.assertEqual(page.get('/health')[0], 200)
                self.assertLess(time.monotonic() - begun, 5)
        self.assertEqual(self.decisions(h), [])


class WhatIsShown(_Case):

    def test_the_lists(self):
        h, page = self.plan_held()
        status, got = page.get('/decisions')
        self.assertEqual((status, got['ready']), (200, {
            'ok': True, 'code': ''}))
        (request,) = self.requests(h)
        (row,) = got['requests']
        self.assertEqual(row, {
            'request': request['request'], 'ticket': TID,
            'type': 'plan-approval', 'reason': 'approval-missing',
            'created': request['ts'], 'expires': request['expires'],
            'content_id': request['content_id'],
            'size': request['snapshot']['size']})
        self.assertEqual(got['held'], [{
            'ticket': TID, 'kind': 'decision', 'reason': 'approval-missing',
            'hold': h.hold()['hold_id'], 'epic': ''}])
        self.assertEqual((got['waiting'], got['blocked'], got['dropped']),
                         ([], [], []))
        h.sup._spawn_holds.drop('TST-9', 'NO_START_RECORD')
        h.sup._spawn_hold_pass()
        self.assertEqual(page.get('/decisions')[1]['dropped'][0]['tid'],
                         'TST-9')

    def test_not_known_is_not_nothing(self):
        h, page = self.plan_held()
        with mock.patch.object(h.sup, 'held_rows', lambda: None):
            self.assertIsNone(page.get('/decisions')[1]['held'])
        with mock.patch.object(h.rec, 'usable', lambda: False):
            self.assertIsNone(page.get('/decisions')[1]['requests'])
            self.assertEqual(page.get('/decisions/' + 'a' * 32)[1]['code'],
                             'LEDGER_UNAVAILABLE')

    def test_no_text_of_a_worker_in_the_lists(self):
        h, page = self.plan_held()
        with mock.patch.object(h.sup, 'held_rows', lambda: [{
                'tid': TID, 'hold_kind': 'human', 'hold_id': 'x',
                'hold_reason': f'see {SECRET} now'}]):
            self.assertEqual(page.get('/decisions')[1]['held'][0]['reason'],
                             '')

    def test_the_stored_copy_and_not_the_file(self):
        """The request stays what it was when the file changes."""
        h, page = self.plan_held()
        first = page.open()
        self.assertIn('# Plan\n', [p['text'] for p in first['parts']])
        self.assertTrue(all(p['by'] == 'worker' for p in first['parts']))
        self.plan(h, '# Something else\n')
        self.assertEqual(page.open(), first)

    def test_the_page_can_make_the_whole_text_again(self):
        h = self.held()
        page = self.page(h)
        shown = page.open()
        self.assertTrue(shown['snapshot_exact'])
        made = b''
        for part in shown['parts']:
            if part.get('missing'):
                made += f'=== {part["name"]}: missing ===\n'.encode()
                continue
            data = part['text'].encode()
            made += (f'=== {part["name"]} bytes={part["size"]} '
                     f'sha256={part["sha256"]} ===\n').encode() + data
            made += b'' if data.endswith(b'\n') else b'\n'
        self.assertEqual(hashlib.sha256(made).hexdigest(),
                         shown['snapshot_sha256'])

    def test_a_secret_is_hidden_and_said(self):
        h = self.started()
        self.plan(h, f'# Plan\n\tuse {SECRET}\x1b[2J\nbidi ‮ here\n')
        ea.dispatch(h, 'STEP_4')
        h.passes()
        shown = self.page(h).open()
        self.assertNotIn(SECRET, json.dumps(shown))
        self.assertFalse(shown['snapshot_exact'])
        (part,) = [p for p in shown['parts'] if 'simple-fix' in p['name']]
        self.assertEqual(
            (part['exact'], part['hidden'], part['text']),
            (False, 1, '# Plan\n\tuse <redacted> [2J\nbidi   here\n'))
        data = (h.ticket_dir / 'simple-fix.md').read_bytes()
        self.assertEqual((part['size'], part['sha256']),
                         (len(data), hashlib.sha256(data).hexdigest()))

    def test_a_text_without_a_secret_is_not_touched(self):
        h = self.started()
        text = '# Plan\r\n\x1b[2J ‮ ​\n=== a ===\n'
        (h.ticket_dir / 'simple-fix.md').write_bytes(text.encode())
        ea.dispatch(h, 'STEP_4')
        h.passes()
        (part,) = [p for p in self.page(h).open()['parts']
                   if 'simple-fix' in p['name']]
        self.assertEqual((part['exact'], part['text']), (True, text))

    def test_the_earlier_versions_of_a_risk(self):
        h = self.started()
        bad, kept = f'| a | deletes {SECRET} |', '| b | x |'
        names = [hashlib.sha256(t.encode()).hexdigest()
                 for t in (bad, kept, 'lost')]
        h.rec._manifest = lambda tid: {'regression_risks': [
            {'risk': name, 'body': body} for name, body in zip(
                names, (bad, kept, None))]}
        self.notes(h, '# N\n\n## Session Log\n\n### Regression Risk\n\nx\n')
        ea.dispatch(h, 'STEP_4')
        h.passes()
        page = self.page(h)
        shown = page.open()
        self.assertEqual([(r['sha256'], r.get('text'), r.get('exact'),
                           r.get('missing')) for r in shown['risks']], [
            (names[0], '| a | deletes <redacted> |', False, None),
            (names[1], kept, True, None), (names[2], None, None, True)])
        self.assertTrue(shown['risk_aside'])
        (Path(h.rec.root) / 'blobs' / names[1]).unlink()
        self.assertEqual(page.get(f'/decisions/{shown["request"]}')[1][
            'code'], 'CONTENT_UNREADABLE')

    def test_a_list_of_risks_that_was_not_readable(self):
        h, page = self.plan_held()
        self.assertIsNone(page.open()['risks'])

    def test_a_plan_that_a_person_said_no_to(self):
        h, page = self.plan_held()
        self.assertFalse(page.open()['rejected_before'])
        page.click(page.open(), 'reject', 'No.')
        h.passes(2)
        h.worker(ea.RECONCILED, 'PASS')
        h.passes(2)
        self.assertTrue(page.open()['rejected_before'])

    def test_no_utf8(self):
        h = self.started()
        (h.ticket_dir / 'simple-fix.md').write_bytes(b'# P\n\xff\n')
        ea.dispatch(h, 'STEP_4')
        h.passes()
        (part,) = [p for p in self.page(h).open()['parts']
                   if 'simple-fix' in p['name']]
        self.assertEqual((part['exact'], part['hidden'], part['text']),
                         (False, 0, '# P\n�\n'))

    def test_a_copy_that_is_gone_or_changed_shows_nothing(self):
        for break_ in (os.unlink, lambda p: (os.chmod(p, 0o600),
                                             Path(p).write_text('other'))):
            h, page = self.plan_held()
            shown = page.open()
            break_(Path(h.rec.root) / 'blobs' / shown['snapshot_sha256'])
            status, got = page.get(f'/decisions/{shown["request"]}')
            self.assertEqual((status, got['code'], 'parts' in got),
                             (409, 'CONTENT_UNREADABLE', False))

    def test_a_display_that_lies_is_not_taken_apart(self):
        good = cid._display([('a', b'x\n'), ('b', None), ('c', b'y')])
        self.assertEqual(dh.parts_of(good),
                         [('a', b'x\n'), ('b', None), ('c', b'y')])
        for bad in (good[:-1], good + b'z', good.replace(b'x', b'w'),
                    good.replace(b'bytes=2', b'bytes=3'), b'x' + good,
                    good.replace(b'bytes=1', b'bytes=01')):
            self.assertIsNone(dh.parts_of(bad), bad)

    def test_an_id_that_is_none(self):
        h, page = self.plan_held()
        for name in ('a' * 32, 'x', '..%2f', 'A' * 32, 'a' * 33):
            self.assertEqual(page.get('/decisions/' + name)[1]['code'],
                             'REQUEST_UNKNOWN')


class OneClick(_Case):

    def test_approve(self):
        h, page = self.plan_held()
        shown = page.open()
        status, got = page.click(shown, 'approve', client_ref=REF)
        (record,) = self.decisions(h)
        self.assertEqual((status, got), (200, {
            'recorded': True, 'code': 'OK', 'request': shown['request'],
            'duplicate': False, 'durable': True, 'state': 'counts',
            'decision': record['seq'], 'answer': 'approve', 'at': record['ts'], 'channel': 'dashboard',
            'client_ref': REF}))
        self.assertTrue(h.sup._decided_event.is_set())
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])
        after = page.get(f'/decisions/{shown["request"]}')[1]
        self.assertEqual((after['state'], after['decided']['client_ref']),
                         ('decided', REF))
        self.assertEqual(page.get('/decisions')[1]['requests'], [])

    def test_reject(self):
        h, page = self.plan_held()
        self.assertEqual(page.click(page.open(), 'reject', 'Too wide.')[0],
                         200)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])
        (record,) = self.decisions(h)
        self.assertEqual(record['ext'], {'auth': 'session',
                                         'text': 'Too wide.'})

    def test_the_second_click(self):
        """T14: the same is the same; another text or answer is refused and
        the first one stays."""
        h, page = self.plan_held()
        shown = page.open()
        first = page.click(shown, 'reject', 'One.')[1]
        status, again = page.click(shown, 'reject', 'One.')
        self.assertEqual((status, again), (200, {**first,
                                                 'duplicate': True}))
        for answer, text in (('reject', 'Two.'), ('approve', None),
                             ('approve', 'One.')):
            got = page.click(shown, answer, text)
            self.refused(got, 409, 'REQUEST_USED')
            self.assertEqual(got[1]['decided']['decision'],
                             first['decision'])
        self.assertEqual(len(self.decisions(h)), 1)

    def test_a_revoked_decision_is_not_a_repeat(self):
        """It was recorded; the answer says that it does not count now."""
        h, page = self.plan_held()
        shown = page.open()
        first = page.click(shown, 'approve')[1]
        got = h.rec.ledger.append('revoke', {
            'decision_seq': first['decision'], 'reason': 'mistake',
            'operator': dict(dh.OPERATOR), 'channel': 'dashboard'})
        self.assertTrue(got.ok, got)
        h.sup._decided_event.clear()
        status, again = page.click(shown, 'approve')
        self.assertEqual((status, again), (200, {
            **first, 'duplicate': False, 'state': 'revoked'}))
        self.assertFalse(h.sup._decided_event.is_set())

    def test_the_plan_changes_between(self):
        """T07."""
        h, page = self.plan_held()
        shown = page.open()
        self.plan(h, '# Another\n')
        self.refused(page.click(shown, 'approve'), 409, 'CONTENT_CHANGED')
        (h.ticket_dir / 'simple-fix.md').unlink()
        self.refused(page.click(shown, 'approve'), 409, 'CONTENT_UNREADABLE')
        self.assertEqual(self.decisions(h), [])
        self.plan(h, '# Plan\n')
        self.assertEqual(page.click(shown, 'approve')[0], 200)

    def test_after_its_time(self):
        """T13."""
        h, page = self.plan_held()
        shown = page.open()
        late = h.rec.ledger.now() + dc.DEFAULT_TTL_SECS + 1
        with mock.patch.object(h.rec.ledger, 'now', lambda: late):
            self.refused(page.click(shown, 'approve'), 409,
                         'REQUEST_EXPIRED')
            self.assertEqual(page.get(
                f'/decisions/{shown["request"]}')[1]['state'], 'expired')
            self.assertEqual(page.get('/decisions')[1]['requests'], [])
        self.assertEqual(self.decisions(h), [])

    def test_a_page_of_an_older_request(self):
        """T53."""
        h, page = self.plan_held()
        shown = page.open()
        self.plan(h, '# Another\n')
        h.sup._asks_made.clear()
        h.passes(2)
        newer = page.open()
        self.assertNotEqual(newer['request'], shown['request'])
        self.refused(page.click(shown, 'approve'), 409, 'REQUEST_SUPERSEDED')
        # The old text under the new id is refused too.
        self.refused(page.click({**shown, 'request': newer['request']},
                                'approve'), 409, 'CLIENT_STALE')
        self.refused(page.click({**newer, 'snapshot_sha256': None},
                                'approve'), 409, 'CLIENT_STALE')
        self.assertEqual(self.decisions(h), [])

    def test_an_answer_that_is_none(self):
        h, page = self.plan_held()
        shown = page.open()
        for answer in ('yes', '', 'confirm', '#0', '#3', '#x', 'Approve'):
            self.refused(page.click(shown, answer, 'x'), 400,
                         'ANSWER_INVALID')
        self.refused(page.click({**shown, 'request': 'a' * 32}, 'approve'),
                     404, 'REQUEST_UNKNOWN')

    def test_the_same_click_is_answered_whatever_came_after(self):
        """The first answer was lost. fleetd is not ready any more and
        another request took the place: still "recorded"."""
        h, page = self.plan_held()
        shown = page.open()
        self.assertEqual(page.click(shown, 'approve')[0], 200)
        self.assertEqual(page.withdraw('No.', 'c9')[0], 200)
        h.sup._self_check = m.self_check(False)
        before = len(h.records())
        for got in (page.click(shown, 'approve'), page.withdraw('No.', 'c9')):
            self.assertEqual((got[0], got[1]['recorded'],
                              got[1]['duplicate']), (200, True, True))
        for got in (page.click(shown, 'reject', 'No.'),
                    page.withdraw('Other.', 'c9')):
            self.refused(got, 409, 'REQUEST_USED')
            self.assertIn('decision', got[1]['decided'])
        self.assertEqual(len(h.records()), before)

    def test_t86_a_ledger_that_was_set_aside(self):
        """After a restore the ledger is set aside. The old requests and
        clicks are unknown to the new one, so none counts again."""
        h, page = self.plan_held()
        shown = page.open()
        self.assertEqual(page.click(shown, 'approve')[0], 200)
        page.server.shutdown()
        self.restart(h, ledger=False)
        page = self.page(h)
        self.refused(page.click(shown, 'approve'), 404, 'REQUEST_UNKNOWN')
        self.refused(page.withdraw(), 409, 'TICKET_UNKNOWN')
        self.assertEqual(page.get('/decisions')[1]['requests'], [])
        self.assertEqual(self.decisions(h), [])
        self.assertFalse(h.rec.approved_by_person(m.TID))

    def test_not_ready(self):
        h, page = self.plan_held()
        shown = page.open()
        h.sup._self_check = m.self_check(False)
        for got in (page.click(shown, 'approve'), page.withdraw()):
            self.refused(got, 503, 'NOT_READY')
            self.assertEqual(got[1]['why'], 'SELF_CHECK_FAILED')
        self.assertEqual(page.get('/decisions')[1]['ready'], {
            'ok': False, 'code': 'SELF_CHECK_FAILED'})
        self.assertEqual(page.open(), shown)   # reading goes on
        self.assertEqual(self.decisions(h), [])


class ABadMoment(_Case):
    """A kill before and after the record, a slow ledger, a full disk: each
    ends in "recorded" or "not recorded", and the same click again settles
    what is not known."""

    def both(self):
        """(harness, page, the click) for a decision and for a Withdraw."""
        h, page = self.plan_held()
        shown = page.open()
        yield h, page, lambda: page.click(shown, 'reject', 'Stop.',
                                          client_ref=REF)
        h, page = self.plan_held()
        yield h, page, page.withdraw

    def test_a_busy_ledger(self):
        for h, page, click in self.both():
            real = h.rec.decide
            with mock.patch.object(h.rec, 'decide', lambda tid, write, **_: real(
                    tid, write, timeout=0.2)), h.rec._drain_lock:
                self.refused(click(), 503, 'LEDGER_BUSY')
            with mock.patch.object(h.rec, 'decide', lambda tid, write, **_: real(
                    tid, write, timeout=0.2)), mock.patch.object(
                    h.rec.ledger, 'run_locked',
                    lambda action: lg.Result(lg.LEDGER_BUSY)), \
                    mock.patch.object(dh, '_find', lambda *a: dc.View(
                        self.requests(h)[0], 'open', None, False)):
                self.refused(click(), 503, 'LEDGER_BUSY')
            self.assertEqual(self.decisions(h), [])
            self.assertEqual(click()[0], 200)

    def test_one_deadline_and_health_answers(self):
        """The ledger's lock is held by another process. The click ends
        within its one deadline, not recorded, and `/health`, asked at the
        same time, is answered within `fleetd-http.sh`'s 10 seconds."""
        import fcntl
        for h, page, click in self.both():
            fd = os.open(os.path.join(h.rec.ledger.root, lg.LOCK_NAME),
                         os.O_RDWR | os.O_CREAT, 0o600)
            self.addCleanup(os.close, fd)
            fcntl.flock(fd, fcntl.LOCK_EX)
            got, health = [], []
            begun = time.monotonic()
            worker = threading.Thread(target=lambda: got.append(click()))
            worker.start()
            time.sleep(0.2)
            health.append(page.raw('GET', '/health')[0])
            health.append(time.monotonic() - begun)
            worker.join(15)
            took = time.monotonic() - begun
            fcntl.flock(fd, fcntl.LOCK_UN)
            self.refused(got[0], 503, 'LEDGER_BUSY')
            self.assertLessEqual(took, dh.CALL_SECS + 1)
            self.assertEqual(health[0], 200)
            self.assertLess(health[1], 8)
            self.assertEqual(self.decisions(h), [])
            # The writer's own lock: the write waits for what is left.
            with h.rec._drain_lock, mock.patch.object(dh, 'CALL_SECS', 1):
                begun = time.monotonic()
                self.refused(click(), 503, 'LEDGER_BUSY')
                self.assertLess(time.monotonic() - begun, 2)
            self.assertEqual(click()[0], 200)

    def test_a_begun_write_is_not_known_at_the_deadline(self):
        for h, page, click in self.both():
            real, calls = h.rec.decide, []

            def decide(tid, write, timeout=5.0):
                calls.append(1)
                if len(calls) > 1:
                    time.sleep(0.2)
                    return lg.LEDGER_BUSY   # the write did not run
                with mock.patch.object(
                        h.rec.ledger, 'append_locked', lambda *a, **k: (
                            lg.Result(lg.LEDGER_OUTCOME_UNKNOWN))):
                    return real(tid, write, timeout=timeout)
            begun = time.monotonic()
            with mock.patch.object(h.rec, 'decide', decide), \
                    mock.patch.object(dh, 'CALL_SECS', 1.5):
                status, answer = click()
            self.assertLessEqual(time.monotonic() - begun, 2.5)
            self.assertGreater(len(calls), 1)
            self.assertEqual((status, answer['code'], answer['recorded']),
                             (503, 'LEDGER_OUTCOME_UNKNOWN', None))
            self.assertEqual(self.decisions(h), [])
            self.assertEqual(click()[0], 200)

    def test_an_unsure_write_then_a_busy_one(self):
        """The first try may be in the ledger; the next one runs its write
        but meets a busy ledger, so the repeat rule never looked: still not
        known, never "not recorded" (review-code-E4 R1)."""
        for h, page, click in self.both():
            real, calls = h.rec.decide, []

            def decide(tid, write, timeout=5.0):
                calls.append(1)
                if len(calls) > 1:
                    with mock.patch.object(h.rec.ledger, 'run_locked',
                                           lambda action: lg.Result(
                                               lg.LEDGER_BUSY)):
                        write()
                    time.sleep(0.2)
                    return lg.LEDGER_BUSY
                with mock.patch.object(
                        h.rec.ledger, 'append_locked', lambda *a, **k: (
                            lg.Result(lg.LEDGER_OUTCOME_UNKNOWN))):
                    return real(tid, write, timeout=timeout)
            with mock.patch.object(h.rec, 'decide', decide), \
                    mock.patch.object(dh, 'CALL_SECS', 1.5):
                status, answer = click()
            self.assertGreater(len(calls), 1)
            self.assertEqual((status, answer['code'], answer['recorded']),
                             (503, 'LEDGER_OUTCOME_UNKNOWN', None))
            self.assertEqual(click()[0], 200)

    def test_a_new_run_between_search_and_write(self):
        """A Withdraw whose run changed after the click records nothing
        (review-code-E4 R2)."""
        h, page = self.plan_held()
        real, calls = h.rec.epoch_of, []

        def epoch_of(tid):
            calls.append(1)
            return real(tid) + (1 if len(calls) > 1 else 0)
        with mock.patch.object(h.rec, 'epoch_of', epoch_of):
            self.refused(page.withdraw(), 409, 'CLIENT_STALE')
        self.assertEqual(self.decisions(h), [])
        self.assertEqual(page.withdraw()[0], 200)

    def test_a_full_disk(self):
        for h, page, click in self.both():
            def full(*args, **kwargs):
                raise OSError(errno.ENOSPC, 'full')
            with mock.patch.object(lg.Ledger, 'append_locked', lambda *a: (
                    lg.Result(lg.LEDGER_WRITE_FAILED))):
                self.refused(click(), 503, 'LEDGER_WRITE_FAILED')
            self.assertEqual(self.decisions(h), [])
            self.assertEqual(click()[0], 200)
            self.assertEqual(len(self.decisions(h)), 1)

    def test_a_write_whose_end_is_not_known(self):
        """The record is there, the ledger could not say so: the repeat rule
        finds it."""
        for h, page, click in self.both():
            real, count = h.rec.ledger.append_locked, []

            def unsure(kind, *args):
                got = real(kind, *args)
                if kind == 'decision' and not count:
                    count.append(1)
                    return lg.Result(lg.LEDGER_OUTCOME_UNKNOWN)
                return got
            with mock.patch.object(h.rec.ledger, 'append_locked', unsure):
                status, got = click()
            self.assertEqual((status, got['recorded'], got['duplicate']),
                             (200, True, True))
            self.assertEqual(len(self.decisions(h)), 1)

    def test_never_known(self):
        for h, page, click in self.both():
            with mock.patch.object(lg.Ledger, 'append_locked', lambda *a: (
                    lg.Result(lg.LEDGER_OUTCOME_UNKNOWN))):
                self.refused(click(), 503, 'LEDGER_OUTCOME_UNKNOWN', None)

    def test_an_error_after_the_record(self):
        for h, page, click in self.both():
            with mock.patch.object(h.rec, '_see_fault', side_effect=[
                    None, None, ValueError('x')] + [None] * 20):
                status, got = click()
            self.assertIn((status, got['recorded']), ((200, True),
                                                      (503, False)))
            self.assertEqual(got['recorded'], bool(self.decisions(h)))

    def test_an_error_nobody_thought_of(self):
        h, page = self.plan_held()
        with mock.patch.object(h.sup, '_enforce_ready',
                               side_effect=ValueError('x')):
            self.refused(page.withdraw(), 500, 'INTERNAL', None)
        self.assertEqual(page.get('/health')[0], 200)

    def test_an_error_after_the_append(self):
        """An error in the middle of a write: never "not recorded"."""
        for h, page, click in self.both():
            real = lg.Ledger.append_locked

            def broken(ledger, kind, *args, **kwargs):
                got = real(ledger, kind, *args, **kwargs)
                if kind == 'decision':
                    raise RuntimeError('x')
                return got
            with mock.patch.object(lg.Ledger, 'append_locked', broken):
                got = click()
            self.assertEqual((got[0], got[1]['code'], got[1]['recorded']),
                             (500, 'INTERNAL', None))
            self.assertEqual(len(self.decisions(h)), 1)
            got = click()
            self.assertEqual((got[0], got[1]['recorded']), (200, True))
            self.assertEqual(len(self.decisions(h)), 1)

    def test_killed_at_each_append(self):
        """Killed before an append: the records so far are what there is.
        Nothing of it reads as a decision, and the click again is taken."""
        class Killed(BaseException):
            pass
        for number, left in ((1, []), (2, ['request'])):
            h = self.started(complexity='simple', seed=eq.AUTO)
            page = self.page(h)
            real, count = h.rec.ledger.append_locked, []

            def dying(kind, *args):
                count.append(kind)
                if len(count) == number:
                    raise Killed
                return real(kind, *args)
            before = len(h.records())
            with mock.patch.object(h.rec.ledger, 'append_locked', dying), \
                    self.assertRaises(Killed):
                dh._withdraw(h.sup, '', {
                    'ticket': TID, 'answer': 'reject', 'text': 'Stop.',
                    'client_ref': REF, 'auth': 'session'})
            self.assertEqual([r['kind'] for r in h.records()[before:]], left)
            # The request left behind is shown to nobody and holds nothing.
            self.assertEqual(page.get('/decisions')[1]['requests'], [])
            for request in self.requests(h):
                got = page.get(f'/decisions/{request["request"]}')
                self.assertEqual(got[1]['code'], 'REQUEST_UNKNOWN')
            self.assertIsNone(h.hold())
            self.assertEqual(page.withdraw()[0], 200)
            ea.dispatch(h, 'STEP_4')
            h.passes(2)
            self.assertEqual(self.spawned(h), ['STEP_3_5'])

    def test_a_record_changed_by_hand(self):
        """T49, for a decision of this interface."""
        h, page = self.plan_held()
        self.assertEqual(page.click(page.open(), 'reject', 'No.')[0], 200)
        (record,) = self.decisions(h)
        for path in Path(h.rec.root).glob('*.jsonl'):
            text = path.read_text()
            if '"answer":"reject"' in text:
                os.chmod(path, 0o600)
                path.write_text(text.replace('"answer":"reject"',
                                             '"answer":"approve"'))
        found = lg.scan(h.rec.root)
        self.assertTrue(found.error)
        self.assertIn(str(record['seq']), str(found.error)
                      + str(getattr(found, 'detail', '')) + repr(found))


class Withdraw(_Case):

    def test_an_approved_ticket(self):
        h, page = self.plan_held()
        self.assertEqual(page.click(page.open(), 'approve')[0], 200)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4'])
        status, got = page.withdraw('Not like this.')
        self.assertEqual((status, got['recorded'], got['answer']),
                         (200, True, 'reject'))
        h.worker(('IMPLEMENT|implement|done|x',), 'PASS')
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_4', 'STEP_3_5'])
        record = self.decisions(h)[-1]
        self.assertEqual(record['ext'], {
            'auth': 'session', 'text': 'Not like this.', 'epoch': 1,
            'hold': ''})

    def test_an_auto_ticket(self):
        h = self.started(complexity='simple', seed=eq.AUTO)
        page = self.page(h)
        self.assertEqual(page.withdraw()[0], 200)
        ea.dispatch(h, 'STEP_4')
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])

    def test_a_held_ticket(self):
        """It names the hold of the request it replaces, so the hold ends."""
        h, page = self.plan_held()
        shown, hold = page.open(), h.hold()['hold_id']
        self.assertEqual(page.withdraw()[0], 200)
        self.assertEqual(self.decisions(h)[0]['ext']['hold'], hold)
        self.refused(page.click(shown, 'approve'), 409, 'REQUEST_SUPERSEDED')
        h.passes(2)
        self.assertEqual((h.hold(), self.spawned(h)), (None, ['STEP_3_5']))

    def test_a_held_question_waits_on(self):
        h = self.started(seed=eq.AUTO, complexity='simple')
        self.notes(h, ea.QUESTION)
        ea.dispatch(h, 'STEP_4')
        h.passes()
        page = self.page(h)
        self.assertEqual(page.withdraw()[0], 200)
        self.assertEqual(self.decisions(h)[0]['ext']['hold'], '')
        h.passes(2)
        self.assertEqual(h.hold()['hold_reason'], 'question-open')

    def test_the_second_click(self):
        h, page = self.plan_held()
        first = page.withdraw()[1]
        self.assertEqual(page.withdraw(), (200, {**first,
                                                 'duplicate': True}))
        self.refused(page.withdraw('Other words.'), 409, 'REQUEST_USED')
        self.assertEqual(len(self.decisions(h)), 1)
        # Another click is another "no".
        self.assertFalse(page.withdraw(ref='click-2')[1]['duplicate'])
        self.assertEqual(len(self.decisions(h)), 2)
        # A reference counts in its run only (review S4).
        h.begin(epoch=2)
        got = page.withdraw()[1]
        self.assertEqual((got['recorded'], got['duplicate']), (True, False))
        self.assertEqual(len(self.decisions(h)), 3)

    def test_what_it_does_not_take(self):
        h, page = self.plan_held()
        self.refused(page.withdraw(answer='approve'), 400, 'ANSWER_INVALID')
        self.refused(page.withdraw(answer=None), 400, 'ANSWER_INVALID')
        self.refused(page.withdraw(' '), 400, 'TEXT_NEEDED')
        self.refused(page.withdraw(ref=None), 400, 'BODY_INVALID')
        for ticket in (None, '', 'a/b', 5, TID + '\n'):
            self.refused(page.withdraw(ticket=ticket), 400, 'BODY_INVALID')
        self.refused(page.withdraw(ticket='TST-77'), 409, 'TICKET_UNKNOWN')
        with mock.patch.object(h.sup, 'held_rows', lambda: None):
            self.refused(page.withdraw(), 503, 'STORE_UNAVAILABLE')
        (h.ticket_dir / 'simple-fix.md').unlink()
        got = page.withdraw()
        self.refused(got, 409, 'PLAN_UNREADABLE')
        self.assertIn('"Cancel"', got[1]['message'])
        self.assertEqual(self.decisions(h), [])


class Question(eq._Case, _Case):

    def asked(self, *options):
        """Held with one open question of the worker that ran."""
        h = self.auto()
        if options:
            ea.dispatch(h, 'STEP_4')
            h.worker((eq.block({'text': 'Which one?', 'options': options}),))
            self.intake(h)
        else:
            self.notes(h, ea.QUESTION)
            ea.dispatch(h, 'STEP_4')
        h.passes()
        return h, self.page(h)

    def test_a_free_text(self):
        h, page = self.asked()
        shown = page.open('open-question-answer')
        self.assertEqual((shown['question'], shown['answered_before'],
                          shown['options']), ('Which one?', None, [{
                              'value': 'answered', 'by': 'fleetd',
                              'text_needed': True}]))
        self.refused(page.click(shown, 'answered'), 400, 'TEXT_NEEDED')
        # The file of the worker does not matter any more.
        self.notes(h, '# gone\n')
        self.assertEqual(page.click(shown, 'answered', 'The left.')[0], 200)
        h.passes(2)
        self.assertEqual(self.spawned(h), ['STEP_3_5'])

    def test_the_options_of_a_worker(self):
        h, page = self.asked('left', f'use {SECRET}', '#1', 'right')
        shown = page.open('open-question-answer')
        self.assertEqual(
            [(o['value'], o['by'], o['text_needed'])
             for o in shown['options']],
            [('left', 'worker', False), ('right', 'worker', False),
             ('answered', 'fleetd', True)])
        self.assertEqual(page.click(shown, 'right')[0], 200)
        self.assertEqual(self.decisions(h)[0]['answer'], 'right')


class Resume(_Case):

    def stop(self, h, epic='INIT-1', text=None):
        path = Path(h.state_dir) / f'stop-{epic}.json'
        path.write_text(text if text is not None else json.dumps({
            'initiative_id': epic, 'tickets': [TID, 'TST-2', 5, 'x y'],
            'reason': '', 'stopped_at': m.CLICK}))
        return path

    def resume(self, page, epic='INIT-1', **more):
        return page.post('/resume', {'epic_id': epic, **more})

    def test_it_takes_exactly_this_stop_away(self):
        h = self.harness()
        page = self.page(h)
        gone, stays = self.stop(h), self.stop(h, 'INIT-12')
        queue, records = h.queued(), h.records()
        with mock.patch.object(h.sup, '_facts_manifest',
                               side_effect=AssertionError):
            self.assertEqual(self.resume(page), (200, {
                'epic': 'INIT-1', 'resumed': True, 'tickets': [TID,
                                                               'TST-2']}))
        h.drain()
        self.assertEqual((gone.exists(), stays.exists(), h.queued(),
                          h.records()[:len(records)], h.forks),
                         (False, True, queue, records, []))
        # One note: who let which epic go on, and what its stop held.
        note, = h.records()[len(records):]
        self.assertEqual((note['kind'], note['topic'], note['ext']['ticket'],
                          note['ext']['by'], note['ext']['tickets']),
                         ('note', 'epic-resumed', 'INIT-1', 'dashboard',
                          [TID, 'TST-2']))
        self.assertTrue(h.sup._decided_event.is_set())
        # A second call, and no such stop.
        for epic in ('INIT-1', 'INIT-3'):
            self.assertEqual(self.resume(page, epic), (200, {
                'epic': epic, 'resumed': False, 'tickets': []}))

    def test_the_note_comes_after_and_undoes_nothing(self):
        h = self.harness()
        page = self.page(h)
        path = self.stop(h)
        seen = []
        with mock.patch.object(h.rec, 'note', lambda *a: seen.append(
                path.exists()) or False):
            self.assertTrue(self.resume(page)[1]['resumed'])
        self.assertEqual(seen, [False])
        self.stop(h)
        with mock.patch.object(h.rec, 'resumed', side_effect=OSError('x')):
            self.assertTrue(self.resume(page)[1]['resumed'])
        self.assertFalse(path.exists())

    def test_a_stop_that_cannot_be_read(self):
        h = self.harness()
        page = self.page(h)
        for text in ('', '{', '[]', '{"tickets": null}'):
            path = self.stop(h, text=text)
            self.assertEqual(self.resume(page)[1], {
                'epic': 'INIT-1', 'resumed': True, 'tickets': None})
            self.assertFalse(path.exists())

    def test_what_it_does_not_take(self):
        h = self.harness()
        page = self.page(h)
        path = self.stop(h)
        for epic in (None, '', '../x-1', 'INIT-1/../INIT-1', 'INIT-1\n', 5,
                     'init-1'):
            self.refused(self.resume(page, epic), 400, 'BODY_INVALID')
        self.refused(self.resume(page, resume=True), 400, 'BODY_INVALID')
        self.assertTrue(path.exists())

    def test_under_the_lock_of_a_stop(self):
        import subprocess
        h = self.harness()
        page = self.page(h)
        path = self.stop(h)
        lock = (f'{sup_mod._queue_file_path(h.sup._state_dir)}'
                f'.INIT-1.dispatch.lock')
        holder = subprocess.Popen(
            ['flock', lock, 'bash', '-c', 'echo in; read -r _'],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(holder.stdout.close)
        holder.stdout.readline()
        with mock.patch.object(sup_mod, 'RESUME_LOCK_SECS', 0.2):
            self.refused(self.resume(page), 503, 'LOCK_BUSY')
        self.assertTrue(path.exists())
        holder.communicate(b'\n')
        self.assertTrue(self.resume(page)[1]['resumed'])

    def test_killed_before_and_after(self):
        """One unlink: before it the epic is stopped, after it it is not."""
        h = self.harness()
        page = self.page(h)
        path = self.stop(h)
        with mock.patch.object(Path, 'unlink', side_effect=OSError('x')):
            self.refused(self.resume(page), 503, 'STOP_NOT_REMOVED')
        self.assertTrue(path.exists())
        self.assertTrue(self.resume(page)[1]['resumed'])
        self.assertFalse(self.resume(page)[1]['resumed'])


class TheMainLoop(unittest.TestCase):

    def sup(self, managed, interval):
        sup = types.SimpleNamespace(
            _deployment=m.MANAGED if managed else m.TWO_USER,
            _shutdown_event=threading.Event(), _cycle_interval=interval,
            _decided_event=threading.Event(), _cycle_due=None)
        sup.wait = lambda: sup_mod.Supervisor._cycle_wait(sup)
        return sup

    def test_a_decision_wakes_it(self):
        sup = self.sup(True, 60)
        threading.Timer(0.1, sup._decided_event.set).start()
        begun = time.monotonic()
        self.assertEqual(sup.wait(), 'woken')
        self.assertLess(time.monotonic() - begun, 5)
        self.assertFalse(sup._decided_event.is_set())
        sup._shutdown_event.set()
        self.assertEqual(sup.wait(), 'stop')

    def test_many_decisions_do_not_put_the_detection_off(self):
        sup, got = self.sup(True, 0.4), []
        until = time.monotonic() + 5
        while 'due' not in got and time.monotonic() < until:
            sup._decided_event.set()
            got.append(sup.wait())
        self.assertIn('due', got)
        self.assertIn('woken', got)

    def test_a_wake_counts_no_cycle(self):
        """100 wakes in one interval: the dispatch and decision passes run
        each time; nothing counted or timed by cycles moves (review S1)."""
        work = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, work, True)
        sup = sup_mod.Supervisor(state_dir=str(work), pidfile=str(
            work / 'test.pid'), port=_find_free_port(), cycle_interval=60)
        calls = []
        for name in ('scan_workers', 'reconcile_orphaned_tickets',
                     'run_detection_cycle', 'lib_sync_cycle',
                     'poll_adopted_workers', '_merge_poll_sweep',
                     '_score_export_sweep', '_ledger_passes',
                     '_spawn_hold_pass', 'version_check_cycle'):
            setattr(sup, name, lambda *a, n=name, **k: calls.append(n))
        waits = ['woken'] * 100 + ['stop']
        sup._cycle_wait = lambda: waits.pop(0)
        with mock.patch.object(sup_mod, 'FLEET_MERGE_POLL_CYCLES', 1):
            sup.run_observe()
        count = {name: calls.count(name) for name in set(calls)}
        self.assertEqual(count['_ledger_passes'], 101)
        self.assertEqual(count['_spawn_hold_pass'], 101)
        for name in ('poll_adopted_workers', 'run_detection_cycle',
                     'lib_sync_cycle', 'version_check_cycle'):
            self.assertLessEqual(count.get(name, 0), 1, name)
        for name in ('_merge_poll_sweep', '_score_export_sweep'):
            self.assertEqual(count.get(name, 0), 1, name)

    def test_unmanaged_it_waits_as_before(self):
        sup = self.sup(False, 7)
        sup._decided_event.set()
        sup._shutdown_event = mock.Mock(wait=mock.Mock(return_value=False))
        self.assertEqual(sup.wait(), 'due')
        sup._shutdown_event.wait.assert_called_once_with(timeout=7)


class TextAtItsLimits(_Case):
    """`docs/decision-interface.md`: "at most 4000 characters, no control
    characters but line break and tab". The control characters are those
    below U+0020 and U+007F to U+009F; the first character after them
    (a no-break space) is text."""

    def test_the_first_and_the_last_character_on_each_side(self):
        h, page = self.plan_held()
        shown = page.open()
        for text in ('a\x7f', 'a\x80', 'a\x9f', 'a\x1f', 'x' * 4001):
            with self.subTest(text[:8]):
                self.refused(page.click(shown, 'reject', text), 400,
                             'TEXT_INVALID')
        self.assertEqual(self.decisions(h), [])
        text = 'a\u00a0b~ \n\r\t' + 'x' * (dh.TEXT_LIMIT - 8)
        self.assertEqual((len(text), dh.TEXT_LIMIT), (4000, 4000))
        status, got = page.click(shown, 'reject', text)
        self.assertEqual((status, got.get('recorded')), (200, True), got)
        (record,) = self.decisions(h)
        self.assertEqual(record['ext']['text'], text)


class TheSecondClickAndItsContentId(_Case):
    """Today's rule, pinned (`docs/decision-interface.md`, "A second
    click"; `decisions.record_decision`, check 5): a request is one content
    id, a decision that is there is found before every other check, and
    the same answer and text are the same decision, whatever `content_id`
    and `snapshot_sha256` the second body holds. Whether such a body is to
    be refused instead is the owner's decision; this test then changes."""

    def test_another_content_id_is_still_the_first_decision(self):
        h, page = self.plan_held()
        shown = page.open()
        first = page.click(shown, 'reject', 'One.')[1]
        before = h.records()
        other = {**shown, 'content_id': 'f' * 64, 'snapshot_sha256': 'e' * 64}
        self.assertNotEqual(other['content_id'], shown['content_id'])
        status, again = page.click(other, 'reject', 'One.')
        self.assertEqual((status, again), (200, {**first,
                                                 'duplicate': True}))
        self.assertEqual(again['decision'], first['decision'])
        # Another text with it is refused as ever, and nothing is written.
        self.refused(page.click(other, 'reject', 'Two.'), 409,
                     'REQUEST_USED')
        self.assertEqual(h.records(), before)
        (record,) = self.decisions(h)
        self.assertEqual(record['content_id'], shown['content_id'])


if __name__ == '__main__':
    unittest.main()
