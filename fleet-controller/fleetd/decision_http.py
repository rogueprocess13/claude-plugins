"""The decision interface of a managed fleetd (control-enforcement, slice E4):
the routes by which a person's decision comes in. `docs/decision-interface.md`
is the contract with the program that draws the page; `ROUTES` lists the
routes.

In every other deployment none of the paths exist (`serve` gives False and
the caller answers as for any unknown path).

This is the one place in fleetd that takes a decision from outside:

- Every route, the reading ones too, needs the Unix socket with its check of
  who connects, and the control token.
- The route sets the channel and the operator. What a body says of them is
  logged and not used.
- What is shown comes from control's own stored copies, hashed again, never
  from a file in the workspace. What a worker wrote is marked so and goes
  out with secrets hidden, and the answer says where something is hidden.
- Each POST ends with `recorded`: true (it is in the ledger), false (it is
  not) or null (not known now: the same POST again settles it).
"""

import hashlib
import json
import re
import sys
import threading
import time

try:
    from . import content_id as cid
    from . import decisions as dc
    from . import facts as facts_mod
    from . import gate_hold
    from . import ledger as lg
    from .redact import redact, redact_lines
except ImportError:  # run as a plain script
    from fleetd import content_id as cid
    from fleetd import decisions as dc
    from fleetd import facts as facts_mod
    from fleetd import gate_hold
    from fleetd import ledger as lg
    from fleetd.redact import redact, redact_lines

VERSION = 1
ROUTES = ('GET /decisions', 'GET /decisions/<request>',
          'POST /decisions/<request>', 'POST /decisions', 'POST /resume')

PLAN, QUESTION = 'plan-approval', facts_mod.QUESTION_TYPE
DIRECTIVE = facts_mod.DIRECTIVE_REQUEST_TYPE
TYPES = (PLAN, QUESTION, DIRECTIVE)

#: Who decides: one login stands for everybody until there is an operator
#: list. `auth` in a body says how that login was made. A customer's login
#: is refused here too, whatever the page in front of this does.
OPERATOR = {'id': 'dashboard', 'team': 'local'}
AUTH = ('session', 'bearer')

BODY_LIMIT = 64 * 1024
TEXT_LIMIT = 4000
#: How long one call may take, all its tries together. The server has one
#: thread: `GET /health` waits behind it, and `fleetd-http.sh` gives up after
#: 10 seconds.
CALL_SECS = 4.5

#: code -> (HTTP status, the sentence for a person).
CODES = {
    'TOKEN_INVALID': (401, 'This program may not decide here: its token is '
                           'missing or wrong.'),
    'TOKEN_UNAVAILABLE': (503, 'fleetd has no token yet. Try again in a '
                               'moment.'),
    'CROSS_ORIGIN': (403, 'A web page of another site may not decide here.'),
    'SOCKET_ONLY': (403, 'Decisions are taken on the Unix socket only '
                         '(FLEETD_LISTEN).'),
    'CONTENT_TYPE': (415, 'The body must be application/json.'),
    'BODY_TOO_LARGE': (413, 'This is too long to be sent.'),
    'BODY_INVALID': (400, 'The page sent something that fleetd does not '
                          'understand. Reload the page.'),
    'TEXT_NEEDED': (400, 'Write a text too. It is what the worker goes by.'),
    'TEXT_INVALID': (400, f'The text must have at most {TEXT_LIMIT} '
                          f'characters and no control characters.'),
    'NOT_AUTHORISED': (403, 'This login may not decide.'),
    'NOT_READY': (503, 'fleetd takes no decision now, because a check of '
                       'its own state does not pass. Nothing was recorded. '
                       'Try again later.'),
    'REQUEST_UNKNOWN': (404, 'There is no such request any more. Go back to '
                             'the list.'),
    'REQUEST_SUPERSEDED': (409, 'A newer request took the place of this one. '
                                'Open the newer one.'),
    'REQUEST_USED': (409, 'This request was decided already, with another '
                          'answer or another text. That one counts, and '
                          'yours was not recorded.'),
    'REQUEST_EXPIRED': (409, 'The time for this request is over. A new one '
                             'comes within five minutes.'),
    'ANSWER_INVALID': (400, 'This is not one of the answers of this '
                            'request.'),
    'CLIENT_STALE': (409, 'The page does not show what this request is '
                          'about. Reload the page.'),
    'CONTENT_UNREADABLE': (409, 'What this request is about cannot be read '
                                'now, so nothing can be decided on it. '
                                '"Cancel" ends the ticket without it.'),
    'CONTENT_CHANGED': (409, 'The plan changed. A new request comes within '
                             'five minutes.'),
    'CHANGE_MOVED': (409, 'The Branch Directive changed again, or it was put '
                          'back. Go back to the list.'),
    'TICKET_UNKNOWN': (409, 'This ticket was not started here, so there is '
                            'no approval to withdraw.'),
    'PLAN_UNREADABLE': (409, 'The plan of this ticket cannot be read, so no '
                             '"no" to it can be recorded. "Cancel" ends the '
                             'ticket without it.'),
    'STORE_UNAVAILABLE': (503, 'fleetd cannot read its list of held tickets '
                               'now. Nothing was recorded. Try again.'),
    'LEDGER_BUSY': (503, 'fleetd is busy writing. Nothing was recorded. Try '
                         'again in a moment.'),
    'LEDGER_UNAVAILABLE': (503, 'The record of decisions cannot be used now. '
                                'Nothing was recorded. The operator of this '
                                'installation must look at it.'),
    'LEDGER_WRITE_FAILED': (503, 'The decision could not be written (a full '
                                 'disk, for example). Nothing was recorded.'),
    'LEDGER_OUTCOME_UNKNOWN': (503, 'It is not known whether the decision '
                                    'was written. Send the same again: it '
                                    'counts once.'),
    'LOCK_BUSY': (503, 'The initiative is being changed at this moment. '
                       'Nothing was done. Try again.'),
    'STOP_NOT_REMOVED': (503, 'The stop could not be taken away. The '
                              'initiative is still stopped.'),
    'INTERNAL': (500, 'fleetd met an error. Send the same again: it counts '
                      'once.'),
}
#: A code that leaves open whether the decision is in the ledger.
UNSURE = ('LEDGER_OUTCOME_UNKNOWN', 'INTERNAL')

_REQUEST_ID = re.compile(r'[0-9a-f]{32}\Z')
_HEX64 = re.compile(r'[0-9a-f]{64}\Z')
_CLIENT_REF = re.compile(r'[A-Za-z0-9._:-]{1,128}\Z')
_WORD = re.compile(r'[a-z0-9][a-z0-9-]{0,63}\Z')
_PART = re.compile(rb'=== ([^\n]*?)(?: bytes=(0|[1-9][0-9]*) '
                   rb'sha256=([0-9a-f]{64})|(: missing)) ===\n')

_refused_told = {'at': None, 'count': 0}
#: `until`: the monotonic time the call of this thread must end by.
_call = threading.local()


def left():
    """Seconds left of the call now served (never below 0)."""
    return max(0.0, getattr(_call, 'until', 0.0) - time.monotonic())


class Refused(Exception):
    """The request ends with `code`. `more`: further fields of the
    answer."""

    def __init__(self, code, **more):
        super().__init__(code)
        self.code = code
        self.more = more


def _log(text):
    print(f'fleetd: decision interface: {text}', file=sys.stderr)


def authorise(operator, channel, type_, _ticket):
    """`decisions.record_decision` asks this first."""
    return (operator == OPERATOR and channel == dc.DASHBOARD_CHANNEL
            and type_ in TYPES)


# ── The way in ──────────────────────────────────────────────────────────────

def serve(handler, supervisor, method):
    """Answer one request of `handler` (a `HealthHandler`). False when the
    path is none of these: then nothing was read or sent."""
    if supervisor is None or not supervisor._deployment.managed:
        return False
    path = handler.path.split('?', 1)[0]
    found = _route(method, path)
    if found is None:
        return False
    action, request_id = found
    post = method == 'POST'
    _call.until = time.monotonic() + CALL_SECS
    try:
        _admit(handler, post)
        body = _body(handler) if post else None
        status, payload = 200, action(supervisor, request_id, body)
    except Refused as refusal:
        status, message = CODES[refusal.code]
        payload = {'code': refusal.code, 'message': message, **refusal.more}
        if post:
            payload['recorded'] = (None if refusal.code in UNSURE else False)
    except OSError:
        raise  # the caller is gone
    except Exception as exc:  # noqa: BLE001 - a person waits for an answer
        _log(f'{method} {path} failed ({type(exc).__name__}: {exc})')
        status, message = CODES['INTERNAL']
        payload = {'code': 'INTERNAL', 'message': message}
        if post:
            payload['recorded'] = None
    handler._send_json(status, payload)
    return True


def _route(method, path):
    if method == 'GET' and path == '/decisions':
        return _list, ''
    if method == 'POST' and path == '/decisions':
        return _withdraw, ''
    if method == 'POST' and path == '/resume':
        return _resume, ''
    if path.startswith('/decisions/') and method in ('GET', 'POST'):
        return (_show if method == 'GET' else _decide,
                path[len('/decisions/'):])
    return None


def _admit(handler, post):
    """Refuse whoever may not come in. A browser sends `Origin` with a POST;
    the token is readable by fleetd's own user only."""
    code = ''
    if getattr(handler.server, 'socket_id', None) is None:
        code = 'SOCKET_ONLY'
    else:
        status, _error = handler._post_rejection()
        if status is not None and (post or status != 415):
            code = {401: 'TOKEN_INVALID', 403: 'CROSS_ORIGIN',
                    415: 'CONTENT_TYPE'}.get(status, 'TOKEN_UNAVAILABLE')
    if not code:
        return
    if code in ('TOKEN_INVALID', 'CROSS_ORIGIN', 'SOCKET_ONLY') and not (
            getattr(handler, 'asked_by_check', False)):  # enforce_check
        _tell_refused(code, handler.path)
    if post:
        _drop_body(handler)
    raise Refused(code)


def _drop_body(handler):
    """Take a body that is not used, up to a limit, or the client sees a
    broken connection and not the answer."""
    left = min(_length(handler) or 0, 16 * BODY_LIMIT)
    while left > 0:
        got = len(handler.rfile.read(min(left, BODY_LIMIT)))
        left = left - got if got else 0


def _tell_refused(code, path):
    """One log line a minute at most: the caller chooses how often."""
    told, now = _refused_told, time.monotonic()
    told['count'] += 1
    if told['at'] is not None and now - told['at'] < 60:
        return
    _log(f'refused {told["count"]} time(s), last with {code} for '
         f'{path[:64]!r}')
    told.update(at=now, count=0)


def _length(handler):
    text = handler.headers.get('Content-Length') or ''
    return int(text) if re.fullmatch(r'[0-9]{1,9}', text) else None


def _pairs(pairs):
    found = dict(pairs)
    if len(found) != len(pairs):
        raise ValueError('a name twice')
    return found


def _body(handler):
    length = _length(handler)
    if length is None:
        raise Refused('BODY_INVALID')
    if length > BODY_LIMIT:
        _drop_body(handler)
        raise Refused('BODY_TOO_LARGE')
    data = handler.rfile.read(length)
    try:
        body = json.loads(data.decode('utf-8'), object_pairs_hook=_pairs)
    except (ValueError, RecursionError):
        body = None
    if len(data) != length or not isinstance(body, dict):
        raise Refused('BODY_INVALID')
    return body


def _fields(body, names, ignored=()):
    """The values of `names` in `body`. A name that is not known is an
    error, so that a text under a wrong name is not lost."""
    for name in ignored:
        if name in body:
            _log(f'the field {name!r} of a body is not used')
    extra = set(body) - set(names) - set(ignored)
    if extra:
        raise Refused('BODY_INVALID', field=sorted(extra)[0][:64])
    return [body.get(name) for name in names]


def _checked(body, names):
    """The fields every decision has, checked: (auth, text, client_ref) and
    then the values of `names`."""
    auth, text, ref, *rest = _fields(
        body, ('auth', 'text', 'client_ref', *names),
        ignored=('channel', 'operator'))
    if auth not in AUTH:
        _log(f'a decision with the login {str(auth)[:32]!r} was refused')
        raise Refused('NOT_AUTHORISED')
    text = '' if text is None else text
    if not isinstance(text, str) or len(text) > TEXT_LIMIT or any(
            0xd800 <= ord(c) < 0xe000 or ord(c) < 32 and c not in '\n\r\t'
            or 0x7f <= ord(c) < 0xa0 for c in text):
        raise Refused('TEXT_INVALID')
    if ref is not None and not (isinstance(ref, str)
                                and _CLIENT_REF.match(ref)):
        raise Refused('BODY_INVALID', field='client_ref')
    return (auth, text if text.strip() else '', ref, *rest)


# ── What is shown ───────────────────────────────────────────────────────────

def _recorder(supervisor):
    """The recorder, when the ledger can be read."""
    recorder = supervisor._facts
    if recorder is None or not recorder.usable():
        raise Refused('LEDGER_UNAVAILABLE')
    return recorder


def _ledger_code(code):
    """The ledger's code as one of `CODES`."""
    if code in (cid.BLOB_WRITE_FAILED, cid.BLOB_MISMATCH):
        return 'LEDGER_WRITE_FAILED'
    return code if code in CODES else 'LEDGER_UNAVAILABLE'


def _read(recorder, ask):
    """`ask(ledger)` -> (code, value), tried again while the ledger is busy
    and the call has time left."""
    while True:
        code, value = ask(recorder.ledger)
        if code != lg.LEDGER_BUSY or left() <= lg.LOCK_TIMEOUT_SECS:
            break
    if code != dc.OK:
        raise Refused(_ledger_code(code))
    return value


def _one_line(text, limit=1000):
    """A worker's words on one line."""
    return redact(str(text))[:limit]


def _quote(data):
    """The fields of one text of a worker. With `exact` the text is the
    bytes that `sha256` is the hash of."""
    out = {'by': 'worker', 'size': len(data),
           'sha256': hashlib.sha256(data).hexdigest()}
    try:
        text = data.decode('utf-8')
    except UnicodeDecodeError:
        text = None
    shown, hidden = redact_lines(
        data.decode('utf-8', 'replace') if text is None else text)
    out.update(text=shown, exact=text is not None and not hidden,
               hidden=hidden)
    return out


def parts_of(display):
    """[(name, bytes or None)] of a stored display text, or None when it is
    not made the way `content_id._display` makes one."""
    out, at = [], 0
    while at < len(display):
        head = _PART.match(display, at)
        if head is None:
            return None
        at = head.end()
        name = head.group(1).decode('utf-8', 'replace')
        if head.group(4):
            out.append((name, None))
            continue
        data = display[at:at + int(head.group(2))]
        at += len(data)
        if not data.endswith(b'\n'):
            if display[at:at + 1] != b'\n':
                return None
            at += 1
        out.append((name, data))
    # The hashes too: they are in the text that `_display` makes.
    return out if cid._display(out) == display else None


def _parts(recorder, request):
    """The parts, and whether the page can make the whole shown text again
    from them: nothing is hidden in a text or a name."""
    blob = cid.read_blob(recorder.ledger.root,
                         (request['snapshot'] or {}).get('sha256'))
    parts = parts_of(blob) if blob is not None else None
    if not parts:
        raise Refused('CONTENT_UNREADABLE')
    out = [{'name': _one_line(name), 'missing': True} if data is None
           else {'name': _one_line(name), **_quote(data)}
           for name, data in parts]
    return out, all(
        shown['name'] == name and shown.get('exact', True)
        for shown, (name, _data) in zip(out, parts))


def _options(request):
    """The answers of a request. One that a worker offers is a plain word
    (`facts.block_questions` drops any other)."""
    by_worker = (request.get('ext') or {}).get('options_by') == 'worker'
    return [{'value': option, 'by': 'worker' if by_worker
             and option != facts_mod.ANSWERED else 'fleetd',
             'text_needed': _text_needed(request['type'], option)}
            for option in request['options']]


def _text_needed(type_, answer):
    return (type_, answer) in ((PLAN, 'reject'),
                               (QUESTION, facts_mod.ANSWERED))


def _change_hash(epic, change):
    return hashlib.sha256(json.dumps(
        {'epic': epic, 'episode': change['episode'], 'old': change['old'],
         'new': change['new']},
        sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def _change_now(recorder, request):
    """The change this directive request asks about, or None when the epic
    has another one now or none."""
    change = recorder.directive_change(request['ticket'])
    if change is None or change['new'].get('sha256') != request[
            'content'].get('directive_sha256'):
        return None
    return change


def _directive(supervisor, recorder, request):
    epic = request['ticket']
    change = _change_now(recorder, request)
    if change is None:
        return None

    def value(record, name):
        return _one_line(record['fields'].get(name) or '')
    return {
        'epic': epic, 'change': _change_hash(epic, change),
        'old_present': bool(change['old'].get('present')),
        'new_present': bool(change['new'].get('present')),
        'fields': [{'name': name, 'old': value(change['old'], name),
                    'new': value(change['new'], name),
                    'looser': change['marks'].get(name)
                    == facts_mod.KIND_LOOSEN}
                   for name in facts_mod.DIRECTIVE_FIELDS],
        'held': supervisor.directive_held(epic)}


def _hidden(view):
    """Whether a request is not shown: of another type, or what a killed
    Withdraw left behind (its answer would change nothing)."""
    return (view.request['type'] not in TYPES
            or bool((view.request.get('ext') or {}).get('withdraw')))


def _reason(request):
    found = (request.get('ext') or {}).get('reason')
    if request['type'] == DIRECTIVE:
        return 'directive-changed'
    return found if isinstance(found, str) and _WORD.match(found) else ''


def _head(view):
    request = view.request
    return {'request': request['request'], 'ticket': request['ticket'],
            'type': request['type'], 'reason': _reason(request),
            'created': request['ts'], 'expires': request['expires'],
            'content_id': request['content_id'],
            'size': (request['snapshot'] or {}).get('size')}


def _list(supervisor, _request_id, _body_):
    recorder = supervisor._facts
    ready = supervisor._enforce_ready()
    out = {'version': VERSION, 'ready': {'ok': ready.ok, 'code': ready.code},
           'requests': None, 'held': None}
    if recorder is not None and recorder.usable():
        try:
            views = _read(recorder, lambda ledger: dc.open_requests(
                ledger, TYPES))
            out['requests'] = [
                _head(view) for view in views if not _hidden(view)
                and (view.request['type'] != DIRECTIVE
                     or _change_now(recorder, view.request))]
        except Refused:
            pass  # null: not known, never "none"
    out['held'] = supervisor.held_list()
    state = supervisor._health_state
    for name, key in (('waiting', 'spawn_held'), ('blocked', 'blocked'),
                      ('dropped', 'dropped')):
        out[name] = list(state.get(key) or ())
    return out


def _find(recorder, request_id):
    if not _REQUEST_ID.match(request_id):
        raise Refused('REQUEST_UNKNOWN')
    view = _read(recorder, lambda ledger: dc.view(ledger, request_id))
    if _hidden(view):
        raise Refused('REQUEST_UNKNOWN')
    return view


def _decision(record):
    """What was decided. Not the text: it stays in the ledger."""
    return {'decision': record['seq'], 'answer': _one_line(record['answer']),
            'at': record['ts'], 'channel': record['channel'],
            'client_ref': record['client_ref']}


def _show(supervisor, request_id, _body_):
    recorder = _recorder(supervisor)
    view = _find(recorder, request_id)
    request, ext = view.request, view.request.get('ext') or {}
    out = {'version': VERSION, **_head(view), 'state': view.state,
           'options': _options(request)}
    if view.decision is not None:
        out['decided'] = _decision(view.decision)
    if request['type'] == DIRECTIVE:
        out['directive'] = _directive(supervisor, recorder, request)
        out['snapshot_sha256'] = None
        # A "no" to this very change keeps its tickets held, and the
        # question is asked again: the page says so.
        out['rejected_before'] = bool(view.rejected and view.state == dc.OPEN)
        return out
    out['snapshot_sha256'] = request['snapshot']['sha256'] if request[
        'snapshot'] else None
    out['parts'], out['snapshot_exact'] = _parts(recorder, request)
    if request['type'] == QUESTION:
        out['question'] = _one_line(ext.get('text') or '')
        out['answered_before'] = (_one_line(ext.get('answered_before') or '?')
                                  if ext.get('again_of') else None)
        return out
    out.update(
        mode=ext.get('mode') or '', **{'class': ext.get('class') or ''},
        other_plan=_one_line(ext.get('other_plan') or ''),
        rejected_before=bool(view.rejected and view.state == dc.OPEN
                             or ext.get('same_as_rejected')),
        risks=_risks(recorder, ext), risk_aside=bool(ext.get('risk_aside')))
    return out


def _risks(recorder, ext):
    """The earlier versions of the regression risk, or None when they could
    not be read when the request was made."""
    if ext.get('risks') is None:
        return None
    out = []
    for row in ext['risks']:
        if not row.get('text'):
            out.append({'sha256': row['risk'], 'missing': True})
            continue
        data = cid.read_blob(recorder.ledger.root, row['risk'])
        if data is None:
            raise Refused('CONTENT_UNREADABLE')
        out.append(_quote(data))
    return out


# ── What is recorded ────────────────────────────────────────────────────────

def _must_be_ready(supervisor):
    ready = supervisor._enforce_ready()
    if not ready.ok:
        raise Refused('NOT_READY', why=ready.code)


def _written(supervisor, recorder, ticket, write):
    """Run `write()`, which gives an `Outcome`, until it is known what
    became of it or the call has no time left. The outcome; `Refused` when
    nothing was recorded, or with `LEDGER_OUTCOME_UNKNOWN` when a write
    that was begun may be in the ledger."""
    unsure = False
    while True:
        got, broke = [], []

        def once(into=got, failed=broke):
            try:
                into.append(write())
            except Exception:
                failed.append(True)
                raise
            return into[-1]
        code = recorder.decide(ticket, once, timeout=left())
        if broke:
            raise Refused('INTERNAL')  # before or after the append: not known
        if got and got[-1].ok:
            # In the ledger, whatever came after.
            supervisor.decided()
            return got[-1]
        if lg.LEDGER_OUTCOME_UNKNOWN in (code, got[-1].code if got else ''):
            # A write that may be in the ledger. Only a later try that is
            # written settles it (the repeat rule then finds the one before);
            # a busy ledger or any other answer leaves it not known.
            unsure = True
        if code not in (lg.LEDGER_BUSY, lg.LEDGER_OUTCOME_UNKNOWN) or (
                left() <= 0.05):
            break
    raise Refused('LEDGER_OUTCOME_UNKNOWN' if unsure
                  else _ledger_code(code))


def _recorded(outcome, request_id):
    """The answer to a decision that is in the ledger."""
    return {'recorded': True, 'code': outcome.code, 'request': request_id,
            'duplicate': outcome.duplicate, 'durable': outcome.durable,
            'state': 'counts', **_decision(outcome.record)}


def _again(supervisor, recorder, record, answer, text, request_id):
    """The answer when the decision `record` is there already: the same one
    is a repeat (the rule of `decisions.record_decision`). One that was
    revoked, or whose request a newer one took the place of, was recorded
    and is answered with that `state`, not as a repeat."""
    if (record['operator'], record['answer'],
            (record.get('ext') or {}).get('text', '')) != (
                OPERATOR, answer, text):
        raise Refused('REQUEST_USED', decided=_decision(record))
    state = _read(recorder, lambda ledger: dc.state_of(
        ledger, record, request_id))
    if state == 'counts':
        supervisor.decided()
    return {**_recorded(dc.Outcome(dc.OK, record,
                                   duplicate=state == 'counts'), request_id),
            'state': state}


def _decide(supervisor, request_id, body):
    auth, text, ref, answer, content_id, snapshot, change = _checked(
        body, ('answer', 'content_id', 'snapshot_sha256', 'change'))
    if not isinstance(answer, str):
        raise Refused('BODY_INVALID', field='answer')
    if not isinstance(content_id, str) or not _HEX64.match(content_id):
        raise Refused('BODY_INVALID', field='content_id')
    for name, value in (('snapshot_sha256', snapshot), ('change', change)):
        if value is not None and not (isinstance(value, str)
                                      and _HEX64.match(value)):
            raise Refused('BODY_INVALID', field=name)
    recorder = _recorder(supervisor)
    view = _find(recorder, request_id)
    request = view.request
    if view.decision is not None:
        # Before any other check: the caller may ask again because the first
        # answer was lost, and "not recorded" would be wrong.
        return _again(supervisor, recorder, view.decision, answer, text,
                      request_id)
    _must_be_ready(supervisor)
    if _text_needed(request['type'], answer) and not text:
        raise Refused('TEXT_NEEDED')
    if request['type'] == DIRECTIVE and change is None:
        raise Refused('BODY_INVALID', field='change')
    ext = {'auth': auth}
    if text:
        ext['text'] = text
    outcome = None
    try:
        outcome = _written(
            supervisor, recorder, request['ticket'],
            lambda: dc.record_decision(
                recorder.ledger, request_id, answer, OPERATOR,
                dc.DASHBOARD_CHANNEL, ref, content_id, snapshot, authorise,
                lambda: _content_now(recorder, request, change, ext), ext))
    except Refused as refusal:
        if (refusal.code == 'CONTENT_CHANGED'
                and request['type'] == DIRECTIVE):
            raise Refused('CHANGE_MOVED') from None
        if refusal.code == 'REQUEST_USED':
            decision = _find(recorder, request_id).decision
            if decision is not None:
                refusal.more['decided'] = _decision(decision)
        raise
    return _recorded(outcome, request_id)


def _content_now(recorder, request, change, ext):
    """What the request is about, as it is now (`decisions.record_decision`
    compares it with what was asked). For a Branch Directive the decision
    must name the change of this moment: `ext` gets it here, right before
    the record is written."""
    ticket, type_ = request['ticket'], request['type']
    if type_ == PLAN:
        return recorder.plan_now(ticket)
    if type_ == QUESTION:
        # Control's own copy of the question. What the file says now does
        # not matter: the answer is to what the person was shown.
        root, content = recorder.ledger.root, request['content']
        return cid.compute(ticket, type_, request['scheme'],
                           cid.QuestionSource(
            None, content['question'],
            text=cid.read_blob(root, content['question']),
            section=cid.read_blob(root, content['section_sha256'])))
    now = _change_now(recorder, request)
    same = now is not None and _change_hash(ticket, now) == change
    if same:
        ext.update(episode=now['episode'], **{
            'from': now['old'].get('sha256'), 'to': now['new']['sha256']})
    fetched = {'epic': ticket, 'directive_sha256':
               request['content']['directive_sha256'] if same else '0' * 64}
    return cid.compute(ticket, type_, request['scheme'],
                       fetch=lambda *_: fetched, display=False)


def _withdraw(supervisor, _request_id, body):
    """"No" to a plan that nobody is asked about: an approved one, or one of
    a ticket in `auto`. It makes its own request and answers it."""
    auth, text, ref, answer, ticket = _checked(body, ('answer', 'ticket'))
    if answer != 'reject':
        raise Refused('ANSWER_INVALID')
    if not isinstance(ticket, str) or not facts_mod._TICKET.match(ticket):
        raise Refused('BODY_INVALID', field='ticket')
    if ref is None:
        # There is no request that a second click could be known by.
        raise Refused('BODY_INVALID', field='client_ref')
    if not text:
        raise Refused('TEXT_NEEDED')
    recorder = _recorder(supervisor)
    # A `client_ref` counts in this run only: the page makes one per click.
    epoch = recorder.epoch_of(ticket)
    before = _read(recorder, lambda ledger: dc.by_client_ref(
        ledger, ticket, PLAN, ref, epoch))
    if before is not None:
        return _again(supervisor, recorder, before, answer, text,
                      before['request'])
    _must_be_ready(supervisor)
    if recorder.start_of(ticket) is None:
        raise Refused('TICKET_UNKNOWN')
    ext = {'auth': auth, 'text': text}

    def write():
        code, before = dc.by_client_ref(recorder.ledger, ticket, PLAN, ref,
                                        epoch)
        if code != dc.OK:
            return dc.Outcome(code)
        if recorder.epoch_of(ticket) != epoch:
            # A new run began since the click: the "no" was for the one
            # before, and would hold nothing now.
            return dc.Outcome('CLIENT_STALE')
        if before is not None:
            if (before['answer'], (before.get('ext') or {}).get('text')) == (
                    'reject', text):
                return dc.Outcome(dc.OK, before, duplicate=True)
            return dc.Outcome(dc.REQUEST_USED)
        rows = supervisor.held_rows()
        if rows is None:
            return dc.Outcome('STORE_UNAVAILABLE')
        ext['epoch'] = epoch
        # The hold that waits for a decision on the plan ends with this one.
        ext['hold'] = next((
            row['hold_id'] for row in rows if row['tid'] == ticket
            and row['hold_kind'] == gate_hold.DECISION_KIND
            and row['hold_reason'] != 'question-open'), '')
        return dc.request_and_decide(
            recorder.ledger, ticket, PLAN, lambda: recorder.plan_now(ticket),
            facts_mod.QUESTION_PLAN, ['reject'], 'reject', OPERATOR,
            dc.DASHBOARD_CHANNEL, authorise, client_ref=ref, ext=ext,
            request_ext={'withdraw': True, 'epoch': ext['epoch'],
                         'replaces_hold': ext['hold']})
    try:
        outcome = _written(supervisor, recorder, ticket, write)
    except Refused as refusal:
        if refusal.code == 'CONTENT_UNREADABLE':
            raise Refused('PLAN_UNREADABLE') from None
        raise
    return _recorded(outcome, outcome.record['request'])


def _resume(supervisor, _request_id, body):
    """Take the stop of an initiative away. It starts nothing: what waits in
    the queue goes on, and a ticket that is not there is started by a
    person."""
    (epic,) = _fields(body, ('epic_id',))
    if not isinstance(epic, str) or not supervisor.epic_id_ok(epic):
        raise Refused('BODY_INVALID', field='epic_id')
    code, resumed, tickets = supervisor.resume_epic(epic, wait=left())
    if code:
        raise Refused(code)
    return {'epic': epic, 'resumed': resumed, 'tickets': tickets}
