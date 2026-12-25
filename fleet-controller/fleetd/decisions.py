"""The rules of the decision ledger: requests, decisions and voids.

Programme Phase 8 of the trusted control plane (decision-ledger, slice
4). `ledger.py` appends records and knows nothing of what they mean.
This module is the rule layer above it: which record may be written
when. Pure library functions over a `Ledger`.

**Nothing in production imports it with `FLEET_CONTROL_FACTS` off.**
There is no operator list. `terminal_decision.py` supplies the `authorise`
of a person at a terminal, `decision_http.py` (managed only) that of the
dashboard; fleetd's facts writer calls `record_policy` (control-recorded-facts).

**It is not a security boundary.** Every record is `cooperative`
(`ledger.assurance_level()`): any process of fleetd's user can write
the same records by hand.

What the format layer leaves to this one, and where it is done:

- The known words. `type` of a request is one of `ledger_format.TYPES`;
  a policy record may also carry a type of `POLICY_ONLY_TYPES` (no
  person decides those). `channel` is one of `CHANNELS` (and never
  `policy` for a person's decision), a void's `reason` one of
  `VOID_REASONS`.
- A decision is tied to its request. A `decision` record has no
  content, so its ticket, type, scheme, content id and snapshot hash
  are copied from the request under the lock, and for `find_decision`
  a decision that does not agree with its request stands for nothing.
- Who decided. `find_decision` returns a person's decision only,
  unless the caller passes `require_person=False`; the latest "no" of
  a person for the ticket and type stands against every earlier "yes".
- `Result.written` (the record exists) against `Result.ok` (it is
  synced): an `Outcome` with `ok` has a record, and `durable` says
  whether it is synced.
- `LEDGER_OUTCOME_UNKNOWN` is passed up as it is. The caller calls the
  same function again; the ledger reads its files again first, so a
  record that was adopted is found (the open request, or the first
  decision with `duplicate`).

Time (design D6). The time used for expiry is the larger of the
ledger's clock and the time of its last record, so a clock set back
after a later record cannot bring an expired request back. One bound:
when the last record is more than 24 hours ahead of the clock, the
clock is used and `ledger-clock-ahead` is logged (once per writer and
last record, not at every read), so one record
written under a wrong forward clock does not shorten every later
request. Limits: with no record after the expiry, a clock set back makes
the request open again. And a record up to 24 hours ahead is believed,
so a later clock set back inside that bound is not seen: a record ahead
in time plus a clock set back can let an expired request take a
decision. A floor that only rises, or a time source outside the host,
is a requirement for a later phase (`docs/decision-ledger.md`).
"""
import secrets
import sys
import weakref
from collections import namedtuple
from pathlib import Path

try:
    from . import content_id as cid
    from . import ledger as lg
    from . import ledger_format as lf
except ImportError:  # run as a plain script
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fleetd import content_id as cid
    from fleetd import ledger as lg
    from fleetd import ledger_format as lf

OK = 'OK'
# record_decision, in the order the checks run.
LEDGER_UNAVAILABLE = lg.LEDGER_UNAVAILABLE
NOT_AUTHORISED = 'NOT_AUTHORISED'
REQUEST_UNKNOWN = 'REQUEST_UNKNOWN'
REQUEST_SUPERSEDED = 'REQUEST_SUPERSEDED'
REQUEST_USED = 'REQUEST_USED'
REQUEST_EXPIRED = 'REQUEST_EXPIRED'
ANSWER_INVALID = 'ANSWER_INVALID'
CLIENT_STALE = 'CLIENT_STALE'
CONTENT_UNREADABLE = cid.CONTENT_UNREADABLE
CONTENT_CHANGED = 'CONTENT_CHANGED'
# create_request and void.
CONTENT_TOO_LARGE_TO_SHOW = cid.CONTENT_TOO_LARGE_TO_SHOW
TYPE_UNKNOWN = 'TYPE_UNKNOWN'
REASON_UNKNOWN = 'REASON_UNKNOWN'
BAD_ARGUMENT = 'BAD_ARGUMENT'
# find_decision.
NO_DECISION = 'NO_DECISION'

# Types only a policy record carries: no request, no person's decision.
# `phase-spawn` is fleetd's record of a spawn it made. The format's own
# list (`ledger_format.TYPES`) is frozen with the format; this layer adds
# words to its own list instead.
POLICY_ONLY_TYPES = ('phase-spawn',)
TYPES = lf.TYPES + POLICY_ONLY_TYPES
# The fields two policy records of one ticket and type must share for the
# second to be a repeat (`record_policy`).
POLICY_REPEAT_FIELDS = ('scheme', 'content_id', 'answer', 'rule',
                        'generation', 'position')
TERMINAL_CHANNEL = 'terminal'
DASHBOARD_CHANNEL = 'dashboard'

DEFAULT_TTL_SECS = 72 * 3600
CLOCK_AHEAD_BOUND_SECS = 24 * 3600
ASSURANCE_RANK = {'cooperative': 0, 'enforced': 1}


class Outcome:
    """What a rule function gives back.

    `ok`: the call has its record (`record`). `durable`: that record is
    synced; False after `LEDGER_WRITTEN_UNSYNCED`. `duplicate`: nothing
    was written, the record was there already (the repeat rule of a
    decision, the open request of the same content, a void that
    exists). Without `ok`, `code` says why and there is no record,
    except after `LEDGER_OUTCOME_UNKNOWN`: call again.
    """

    def __init__(self, code, record=None, detail='', duplicate=False,
                 durable=True):
        self.code = code
        self.record = record
        self.detail = detail
        self.ok = record is not None and code in (
            OK, lg.LEDGER_WRITTEN_UNSYNCED)
        self.duplicate = bool(duplicate) and self.ok
        self.durable = self.ok and durable and code == OK
        # `request_and_decide` only: the request record it wrote.
        self.request = None

    def __repr__(self):
        return f'Outcome({self.code!r}, detail={self.detail!r})'


def _from_result(result):
    """An append's `Result` as an `Outcome`."""
    if result.written:
        return Outcome(result.code, result.record, result.detail,
                       durable=result.ok)
    return Outcome(result.code, detail=result.detail)


def _locked(ledger, action):
    """Run `action` under the writer's lock. `run_locked` gives its own
    `Result` when it could not run the action (busy, faulted)."""
    result = ledger.run_locked(action)
    if isinstance(result, lg.Result):
        return _from_result(result)
    return result


#: writer -> the last record's time its `ledger-clock-ahead` line named.
_AHEAD_SAID = weakref.WeakKeyDictionary()


def effective_time(ledger):
    """The time expiry is computed from. Call under the lock."""
    now = ledger.now()
    last = ledger.last_ts
    if last is None or last <= now:
        return now
    if last - now > CLOCK_AHEAD_BOUND_SECS:
        # Every read asks, for every open request: one line per last record.
        if _AHEAD_SAID.get(ledger) != last:
            _AHEAD_SAID[ledger] = last
            ledger.log(f'ledger-clock-ahead last={lf.format_ts(last)} '
                       f'now={lf.format_ts(now)} the clock is used')
        return now
    return last


def _expired(request, when):
    expires = request['expires']
    return expires is not None and when >= lf.parse_ts(expires)


def _computed(compute, ticket, type_, scheme):
    """Run a caller's compute function. A `Computed` that is `ok` and is
    for exactly this ticket, type and scheme, else a refusal. The
    content id is computed again here from the content record: the
    function's own `content_id` field is not used."""
    try:
        found = compute()
    except Exception as exc:  # noqa: BLE001 - a failed compute is a refusal
        return None, Outcome(CONTENT_UNREADABLE,
                             detail=f'compute failed ({type(exc).__name__})')
    if not isinstance(found, cid.Computed):
        return None, Outcome(CONTENT_UNREADABLE,
                             detail='compute gave no result')
    if not found.ok:
        code = (found.code if found.code == CONTENT_TOO_LARGE_TO_SHOW
                else CONTENT_UNREADABLE)
        return None, Outcome(code, detail=str(found.detail))
    if (found.ticket, found.type, found.scheme) != (ticket, type_, scheme):
        return None, Outcome(CONTENT_UNREADABLE,
                             detail='computed for another ticket, type or '
                             'scheme')
    try:
        identity = lf.content_id(ticket, type_, scheme, found.content)
    except lf.FormatError as exc:
        return None, Outcome(CONTENT_UNREADABLE, detail=exc.code)
    return (found, identity), None


# ── Requests ────────────────────────────────────────────────────────────────

def create_request(ledger, ticket, type_, compute, question, options,
                   ttl=DEFAULT_TTL_SECS, generation=None, plan_id=None,
                   position=None, ext=None, repeat_ext=()):
    """Ask for one decision. Returns an `Outcome` whose record is the
    request.

    `compute` is a function of no arguments that gives a
    `content_id.Computed` for this ticket and type (the caller binds the
    sources). It runs first; a refusal from it means no request. Its
    stored copies are written under `blobs/` before the request record.

    One request is open per (ticket, type). A new one names the open one
    in `supersedes`. A call with the same ticket, type, scheme, content
    id and generation as the open, unexpired request writes nothing and
    returns that request with `duplicate`, also when its `ext` differs.
    For a name in `repeat_ext` the value in `ext` must agree too.

    `ext` is the caller's extra data; the list of stored copies is added
    to it.
    """
    if type_ not in lf.TYPES:
        return Outcome(TYPE_UNKNOWN, detail=f'{type_!r}')
    if (isinstance(ttl, bool) or not isinstance(ttl, int)
            or not 0 < ttl <= 10 * 365 * 86400):
        return Outcome(BAD_ARGUMENT, detail='ttl')
    if ext is not None and not isinstance(ext, dict):
        return Outcome(BAD_ARGUMENT, detail='ext')
    if ledger.fault:
        return Outcome(LEDGER_UNAVAILABLE, detail=ledger.fault)
    scheme = cid.TYPE_SCHEMES[type_]
    found, refused = _computed(compute, ticket, type_, scheme)
    if refused:
        return refused
    computed, identity = found
    stored = cid.store_blobs(ledger.root, computed.blobs)
    if not stored.ok:
        return Outcome(stored.code, detail=stored.detail)

    def action():
        when = effective_time(ledger)
        before = ledger.index.open_request(ticket, type_)
        if (before is not None and not _expired(before, when)
                and (before['scheme'], before['content_id'],
                     before['generation']) == (scheme, identity, generation)
                and _ext_agrees(before, ext, repeat_ext)):
            return Outcome(OK, before, duplicate=True)
        try:
            expires = lf.format_ts(when + ttl)
        except lf.FormatError as exc:
            return Outcome(BAD_ARGUMENT, detail=exc.detail)
        fields = {
            'request': secrets.token_hex(16),
            'ticket': ticket,
            'type': type_,
            'scheme': scheme,
            'content_id': identity,
            'content': computed.content,
            'question': question,
            'options': options,
            'snapshot': computed.snapshot,
            'expires': expires,
            'generation': generation,
            'plan_id': plan_id,
            'position': position,
            'supersedes': before['request'] if before is not None else None,
        }
        return _from_result(ledger.append_locked(
            'request', fields,
            {**(ext or {}), lg.BLOBS_KEY: sorted(computed.blobs)}))

    return _locked(ledger, action)


def void(ledger, request_id, reason):
    """Close a request without a decision. Returns an `Outcome` whose
    record is the void.

    A request that has a decision is `REQUEST_USED`; one that a later
    request superseded is `REQUEST_SUPERSEDED`; a second void of the
    same request returns the first with `duplicate`. Expiry itself is
    computed and never written; a caller may write `expired` for
    clarity.
    """
    if reason not in lf.VOID_REASONS:
        return Outcome(REASON_UNKNOWN, detail=f'{reason!r}')

    def action():
        index = ledger.index
        if not isinstance(request_id, str) or request_id not in index.requests:
            return Outcome(REQUEST_UNKNOWN)
        if request_id in index.voids:
            return Outcome(OK, index.voids[request_id], duplicate=True)
        if request_id in index.decision_of:
            return Outcome(REQUEST_USED)
        if request_id in index.superseded:
            return Outcome(REQUEST_SUPERSEDED)
        return _from_result(ledger.append_locked(
            'void', {'request': request_id, 'reason': reason}))

    return _locked(ledger, action)


# ── Decisions ───────────────────────────────────────────────────────────────

def _ext(record):
    ext = record.get('ext')
    return ext if isinstance(ext, dict) else {}


def _ext_agrees(record, ext, names):
    """Whether `record` has the values of `ext` for every one of `names`."""
    return all(_ext(record).get(name) == (ext or {}).get(name)
               for name in names)


def _operator_ok(operator):
    return (isinstance(operator, dict) and set(operator) == {'id', 'team'}
            and isinstance(operator['id'], str))


def _authorised(authorise, operator, channel, type_, ticket):
    """True only when the caller's function says exactly True for a
    well-formed operator on a channel a person can use."""
    if not _operator_ok(operator) or channel not in lf.CHANNELS:
        return False
    if channel == lf.POLICY_CHANNEL or not callable(authorise):
        return False
    try:
        return authorise(operator, channel, type_, ticket) is True
    except Exception:  # noqa: BLE001 - a failed check authorises nothing
        return False


def record_decision(ledger, request_id, answer, operator, channel,
                    client_ref, content_id, snapshot_sha256, authorise,
                    compute, ext=None):
    """Record a person's decision on one request. Returns an `Outcome`
    whose record is the decision.

    The checks run in this order, under the writer's lock, and the
    first that fails names the refusal. A refused call writes nothing.

     1. the ledger is open and not faulted        LEDGER_UNAVAILABLE
     2. `authorise(operator, channel, type,
        ticket)` returns True                     NOT_AUTHORISED
     3. the request id is known                   REQUEST_UNKNOWN
     4. no void names it, no later request
        supersedes it                             REQUEST_SUPERSEDED
     5. it has no decision                        REQUEST_USED
     6. the time is before `expires`              REQUEST_EXPIRED
     7. the answer is one of its options          ANSWER_INVALID
     8. the caller's `content_id` and
        `snapshot_sha256` equal the request's     CLIENT_STALE
     9. `compute` can compute the content now     CONTENT_UNREADABLE
    10. that id equals the request's              CONTENT_CHANGED

    Authorisation is before everything about the request, so a caller
    who is not authorised gets the same answer for a request that
    exists and for one that does not. For an unknown request `authorise`
    is asked with type and ticket None. `operator` is `{id, team}`;
    `channel` is a known channel and never `policy`.

    The repeat rule (check 5): a second call with the same request,
    operator, answer and free text (`ext.text`, '' when there is none)
    returns the first decision with `duplicate` and writes nothing. Any
    other second call is `REQUEST_USED`, so a second text is never lost
    behind an `ok`.

    `ext` is the caller's extra data for the decision record; one that is
    not a dict is `BAD_ARGUMENT`, before any check.

    `CONTENT_CHANGED` writes nothing: the request stays open, and works
    again when the bytes are as they were.

    Check 6 is made a second time after check 10, with the clock alone,
    because `compute` takes time and the record's time is read at the
    write: no decision is written with a time after `expires`.

    `compute` is a function of no arguments, as for `create_request`.
    """
    if ext is not None and not isinstance(ext, dict):
        return Outcome(BAD_ARGUMENT, detail='ext')

    def action():
        index = ledger.index
        known = isinstance(request_id, str) and request_id in index.requests
        request = index.requests[request_id] if known else None
        if not _authorised(authorise, operator, channel,
                           request['type'] if known else None,
                           request['ticket'] if known else None):
            return Outcome(NOT_AUTHORISED)
        if not known:
            return Outcome(REQUEST_UNKNOWN)
        if request_id in index.voids or request_id in index.superseded:
            return Outcome(REQUEST_SUPERSEDED)
        first = index.decision_of.get(request_id)
        if first is not None:
            if (first['operator'] == operator and first['answer'] == answer
                    and _ext(first).get('text', '')
                    == (ext or {}).get('text', '')):
                return Outcome(OK, first, duplicate=True)
            return Outcome(REQUEST_USED)
        if _expired(request, effective_time(ledger)):
            return Outcome(REQUEST_EXPIRED)
        if not isinstance(answer, str) or answer not in request['options']:
            return Outcome(ANSWER_INVALID)
        snapshot = request['snapshot']
        shown = snapshot['sha256'] if snapshot is not None else None
        if content_id != request['content_id'] or snapshot_sha256 != shown:
            return Outcome(CLIENT_STALE)
        found, refused = _computed(compute, request['ticket'],
                                   request['type'], request['scheme'])
        if refused:
            return Outcome(CONTENT_UNREADABLE, detail=refused.detail)
        if found[1] != request['content_id']:
            return Outcome(CONTENT_CHANGED)
        # Check 6 once more: the record's time is the clock at the write,
        # and `compute` took time. A record after `expires` is not tied.
        if _expired(request, ledger.now()):
            return Outcome(REQUEST_EXPIRED)
        return _from_result(ledger.append_locked('decision', {
            'request': request_id,
            'ticket': request['ticket'],
            'type': request['type'],
            'scheme': request['scheme'],
            'content_id': request['content_id'],
            'answer': answer,
            'operator': operator,
            'channel': channel,
            'client_ref': client_ref,
            'snapshot_sha256': shown,
        }, ext))

    return _locked(ledger, action)


def _latest_policy(index, ticket, type_):
    """The latest `policy` record of one ticket and type, or None."""
    for record in _of_pair(index, ticket, type_):
        if record['kind'] == 'policy':
            return record
    return None


def record_policy(ledger, ticket, type_, compute, rule, answer='allow',
                  generation=None, position=None, ext=None,
                  repeat_by=POLICY_REPEAT_FIELDS, repeat_ext=()):
    """Record a decision no person made: a `policy` record. Returns an
    `Outcome` whose record is the policy record.

    `type_` is one of `TYPES`. `compute` is a function of no arguments
    that gives a `content_id.Computed` for this ticket and type; call
    `content_id.compute(..., display=False)` in it, since no person is
    shown a policy record and a plan over the display limit must still
    get one. Its stored copies are written under `blobs/` first and the
    record names them in `ext`. `rule` names the rule that decided (a
    lower-case word: `entry-gate`, `phase-dispatch`, ...). `ext` is the
    caller's extra data (keys that start with `_` are refused by the
    ledger).

    Idempotent: when the latest policy record of the ticket and type has
    the same values for every name in `repeat_by` (by default scheme,
    content id, answer, rule, generation and position), nothing is
    written and that record is returned with `duplicate`. Pass a shorter
    `repeat_by` for "one record per content id". For a name in
    `repeat_ext` the value in `ext` must agree too, and a record that was
    revoked is then no repeat: for a caller that needs a record which counts
    now, such as the approval of one run.

    Never a person's decision: `find_decision` passes it over unless the
    caller asks with `require_person=False`.
    """
    if type_ not in TYPES:
        return Outcome(TYPE_UNKNOWN, detail=f'{type_!r}')
    for name in repeat_by:
        if name not in POLICY_REPEAT_FIELDS:
            return Outcome(BAD_ARGUMENT, detail='repeat_by')
    if ext is not None and not isinstance(ext, dict):
        return Outcome(BAD_ARGUMENT, detail='ext')
    if ledger.fault:
        return Outcome(LEDGER_UNAVAILABLE, detail=ledger.fault)
    scheme = cid.TYPE_SCHEMES[type_]
    found, refused = _computed(compute, ticket, type_, scheme)
    if refused:
        return refused
    computed, identity = found
    stored = cid.store_blobs(ledger.root, computed.blobs)
    if not stored.ok:
        return Outcome(stored.code, detail=stored.detail)
    fields = {
        'ticket': ticket,
        'type': type_,
        'scheme': scheme,
        'content_id': identity,
        'content': computed.content,
        'answer': answer,
        'rule': rule,
        'generation': generation,
        'position': position,
    }
    extra = dict(ext or {})
    extra[lg.BLOBS_KEY] = sorted(computed.blobs)

    def action():
        before = _latest_policy(ledger.index, ticket, type_)
        if (before is not None
                and all(before[name] == fields[name] for name in repeat_by)
                and _ext_agrees(before, ext, repeat_ext)
                and not (repeat_ext
                         and before['seq'] in ledger.index.revoked)):
            return Outcome(OK, before, duplicate=True)
        return _from_result(ledger.append_locked('policy', fields, extra))

    return _locked(ledger, action)


def request_and_decide(ledger, ticket, type_, compute, question, options,
                       answer, operator, channel, authorise,
                       ttl=DEFAULT_TTL_SECS, generation=None, plan_id=None,
                       position=None, client_ref=None, ext=None,
                       request_ext=None):
    """Create a request and record a person's decision on it, both under
    one hold of the writer's lock, so no other writer can supersede or
    void the request in between. For a person who decides where the
    question is shown (`terminal_decision.py`). Returns an `Outcome`
    whose record is the decision; `outcome.request` is the request
    record, when one was written.

    The checks, in order; the first that fails names the refusal and
    nothing is written:

    1. the ledger is open and not faulted           LEDGER_UNAVAILABLE
    2. `authorise(operator, channel, type, ticket)`
       says True, for a person's channel            NOT_AUTHORISED
    3. the type is one a person decides             TYPE_UNKNOWN
    4. the answer is one of `options`               ANSWER_INVALID
    5. `compute` can compute the content            CONTENT_UNREADABLE
       (or CONTENT_TOO_LARGE_TO_SHOW)

    The content is computed once, before the lock: the request and the
    decision name that one content id and display snapshot. An open
    request of the ticket and type is superseded by the new one, as in
    `create_request`. `ext` goes on the decision record, `request_ext` on
    the request: a kill between the two leaves the request, and it must say
    what it was for.

    After `LEDGER_OUTCOME_UNKNOWN` on the request, nothing more is
    written; on the decision, the request stands open. Either way read
    the ledger again before a retry.
    """
    if ledger.fault:
        return Outcome(LEDGER_UNAVAILABLE, detail=ledger.fault)
    if not _authorised(authorise, operator, channel, type_, ticket):
        return Outcome(NOT_AUTHORISED)
    if type_ not in lf.TYPES:
        return Outcome(TYPE_UNKNOWN, detail=f'{type_!r}')
    if (isinstance(ttl, bool) or not isinstance(ttl, int)
            or not 0 < ttl <= 10 * 365 * 86400):
        return Outcome(BAD_ARGUMENT, detail='ttl')
    if (not isinstance(options, list) or not isinstance(answer, str)
            or answer not in options):
        return Outcome(ANSWER_INVALID)
    for extra in (ext, request_ext):
        if extra is not None and not isinstance(extra, dict):
            return Outcome(BAD_ARGUMENT, detail='ext')
    scheme = cid.TYPE_SCHEMES[type_]
    found, refused = _computed(compute, ticket, type_, scheme)
    if refused:
        return refused
    computed, identity = found
    stored = cid.store_blobs(ledger.root, computed.blobs)
    if not stored.ok:
        return Outcome(stored.code, detail=stored.detail)
    shown = (computed.snapshot['sha256']
             if computed.snapshot is not None else None)

    def action():
        when = effective_time(ledger)
        before = ledger.index.open_request(ticket, type_)
        try:
            expires = lf.format_ts(when + ttl)
        except lf.FormatError as exc:
            return Outcome(BAD_ARGUMENT, detail=exc.detail)
        request_id = secrets.token_hex(16)
        made = ledger.append_locked('request', {
            'request': request_id,
            'ticket': ticket,
            'type': type_,
            'scheme': scheme,
            'content_id': identity,
            'content': computed.content,
            'question': question,
            'options': options,
            'snapshot': computed.snapshot,
            'expires': expires,
            'generation': generation,
            'plan_id': plan_id,
            'position': position,
            'supersedes': before['request'] if before is not None else None,
        }, {**(request_ext or {}), lg.BLOBS_KEY: sorted(computed.blobs)})
        if not made.written:
            return _from_result(made)
        decided = _from_result(ledger.append_locked('decision', {
            'request': request_id,
            'ticket': ticket,
            'type': type_,
            'scheme': scheme,
            'content_id': identity,
            'answer': answer,
            'operator': operator,
            'channel': channel,
            'client_ref': client_ref,
            'snapshot_sha256': shown,
        }, ext))
        decided.request = made.record
        return decided

    outcome = _locked(ledger, action)
    if not hasattr(outcome, 'request'):
        outcome.request = None
    return outcome


def _tied(index, record):
    """True when a `decision` record agrees with the request it names:
    the request exists and is earlier in the ledger, this is its first
    decision, the four key fields and the snapshot hash are the
    request's, the answer is one of its options, the request was not
    void before the decision, and the decision's time is not after the
    request's `expires`. A `policy` record has no request and is tied
    as it is."""
    if record['kind'] != 'decision':
        return True
    request = index.requests.get(record['request'])
    if request is None or index.decision_of.get(record['request']) is not (
            record):
        return False
    if record['seq'] <= request['seq']:
        return False
    void_ = index.voids.get(record['request'])
    if void_ is not None and void_['seq'] < record['seq']:
        return False
    expires = request['expires']
    if expires is not None and (
            lf.parse_ts(record['ts']) > lf.parse_ts(expires)):
        return False
    snapshot = request['snapshot']
    return (all(record[name] == request[name]
                for name in ('ticket', 'type', 'scheme', 'content_id'))
            and record['answer'] in request['options']
            and record['snapshot_sha256'] == (
                snapshot['sha256'] if snapshot is not None else None))


def _of_pair(index, ticket, type_):
    """Every decision and policy record of one ticket and type, for any
    scheme and content id, the latest first."""
    found = []
    for key, records in index.decisions.items():
        if key[0] == ticket and key[1] == type_:
            found.extend(records)
    found.sort(key=lambda record: record['seq'], reverse=True)
    return found


def find_decision(ledger, ticket, type_, scheme, content_id, answer,
                  minimum='cooperative', require_person=True):
    """The decision that stands for exactly this ticket, type, scheme
    and content id, when its answer is `answer`. Returns an `Outcome`:
    `ok` with the record, or `NO_DECISION`, or the ledger's own code
    (`LEDGER_BUSY`, `LEDGER_UNAVAILABLE`), which is never "no decision".

    A person's decisions for the ticket and type are read from the
    latest to the earliest, for every content id:

    1. A `decision` record that does not agree with its request
       (`_tied`) stands for nothing, and nothing earlier is returned.
    2. A decision with another answer than `answer` ends the search
       with `NO_DECISION`, whatever content it is for, whatever its
       assurance level, and also when a `revoke` names it. So an
       approval of content A, then a rejection of content B, is not an
       approval of A when the files are put back to A. A `revoke` can
       withdraw an approval; a revoke of a rejection brings no earlier
       approval back.
    3. A decision with the answer for other content is passed over.
    4. A decision with the answer for this content: when a `revoke`
       names it, the search ends with `NO_DECISION`. When it is below
       `minimum` (`'enforced'` leaves out cooperative records) it is
       passed over. Otherwise it is returned.

    `require_person` (default True): a `policy` record never satisfies
    the query. With False, and only when rules 1 to 4 ended without a
    result and without a stop, the latest `policy` record for the four
    values is read by rule 2 and rule 4. So a policy record never
    stands against a person's later or earlier "no".

    `ledger` is a `Ledger` (its files are read again first) or a
    `Reader` from `ledger.open_reader`. A `Reader` holds the records of
    the moment it was opened: open a new one for every query, and never
    keep one across a decision.
    """
    if minimum not in ASSURANCE_RANK:
        return Outcome(BAD_ARGUMENT, detail='minimum')
    if require_person not in (True, False):
        return Outcome(BAD_ARGUMENT, detail='require_person')
    wanted = (ticket, type_, scheme, content_id)

    def stands(index, record):
        """(stop, record) by rules 2 and 4 for a record of `wanted`."""
        if record['answer'] != answer or record['seq'] in index.revoked:
            return True, None
        if ASSURANCE_RANK[record['assurance']] < ASSURANCE_RANK[minimum]:
            return False, None
        return True, record

    def look(index):
        policies = []
        for record in _of_pair(index, ticket, type_):
            same = (record['ticket'], record['type'], record['scheme'],
                    record['content_id']) == wanted
            if record['kind'] != 'decision':
                if same:
                    policies.append(record)
                continue
            if not _tied(index, record) or record['answer'] != answer:
                return Outcome(NO_DECISION)
            if not same:
                continue
            stop, found = stands(index, record)
            if stop:
                return Outcome(OK, found) if found else Outcome(NO_DECISION)
        if not require_person:
            for record in policies:
                stop, found = stands(index, record)
                if stop:
                    return (Outcome(OK, found) if found
                            else Outcome(NO_DECISION))
        return Outcome(NO_DECISION)

    if isinstance(ledger, lg.Reader):
        if ledger.fault:
            return Outcome(LEDGER_UNAVAILABLE, detail=ledger.fault)
        return look(ledger.index)
    return _locked(ledger, lambda: look(ledger.index))


# ── What stands for one ticket ──────────────────────────────────────────────

#: `person`: the latest person's decision, 'yes', 'no', 'untied' or 'none';
#: `run` ('this', 'earlier') and `plan` ('same', 'changed') say of which run
#: and for which content it is, '' with 'none'. `policy`: the latest policy
#: approval of this run, 'same', 'changed' or 'none'. `record`: the
#: person's decision record, or None.
Standing = namedtuple('Standing', 'code person run plan policy record')


def standing(ledger, ticket, epoch, content_id, type_='plan-approval'):
    """Every fact the enforcement rule asks about the decisions of one
    ticket and type, in one read. `find_decision` gives `NO_DECISION` for
    "a person said no", "nothing there" and "untied" alike, and looks at
    policy only behind a person's decision.

    `code` is `OK`, `LEDGER_BUSY` or `LEDGER_UNAVAILABLE`. With the last
    two every other field is '' or None: the caller waits.

    The latest `decision` record decides `person`. One that does not agree
    with its request is `untied`. A "reject" is `no` at any level, also
    when a `revoke` names it (rule 2 of `find_decision`). An "approve" is
    `yes` only at the level `enforced` and not revoked. One that does not
    count is passed over, so it never hides an earlier "no" (or an untied
    record); an earlier "yes" behind it does not come back: `none`.

    The run of a decision is its own `ext.epoch`, else its request's; a
    decision without one is of an earlier run. The latest policy record of
    this run counts when it says `allow`, is `enforced` and not revoked. A
    `content_id` of None (no readable plan) is the same as nothing.
    """
    def run_of(index, record):
        for source in (record, index.requests.get(record['request'], {})):
            found = _ext(source).get('epoch')
            if isinstance(found, int) and not isinstance(found, bool):
                return found
        return None

    def plan_of(record):
        return ('same' if content_id is not None
                and record['content_id'] == content_id else 'changed')

    def stands(index, record):
        return (record['assurance'] == 'enforced'
                and record['seq'] not in index.revoked)

    def action():
        index = ledger.index
        records = _of_pair(index, ticket, type_)
        person, run, plan, found = 'none', '', '', None
        passed_over = False
        for record in (r for r in records if r['kind'] == 'decision'):
            if not _tied(index, record):
                person = 'untied'
            elif record['answer'] == 'reject':
                person = 'no'
            elif (record['answer'] != 'approve'
                  or not stands(index, record)):
                passed_over = True
                continue
            elif not passed_over:
                person = 'yes'
            if person != 'none':
                found = record
                run = 'this' if run_of(index, record) == epoch else 'earlier'
                plan = plan_of(record)
            break
        approval = next((r for r in records if r['kind'] == 'policy'
                         and _ext(r).get('epoch') == epoch), None)
        policy = 'none'
        if (approval is not None and approval['answer'] == 'allow'
                and stands(index, approval)):
            policy = plan_of(approval)
        return Standing(OK, person, run, plan, policy, found)

    result = _locked(ledger, action)
    if isinstance(result, Standing):
        return result
    return Standing(lg.LEDGER_BUSY if result.code == lg.LEDGER_BUSY
                    else LEDGER_UNAVAILABLE, '', '', '', '', None)


#: `answer` and `seq`: of the decision that names the hold, '' and None
#: without one. `request`: the pair's open, unexpired request, or None.
#: `rejected`: the content ids whose latest decision is a "reject".
Asked = namedtuple('Asked', 'code answer seq request rejected')


def asked(ledger, ticket, hold, type_='plan-approval'):
    """What became of the question a hold asks, in one read: the latest
    decision of the ticket that names `hold`, in its own `ext.hold` or its
    request's, and the request that is open now.

    `code` is as for `standing`. A decision that does not agree with its
    request names no hold. Whether the decision counts for the step is not
    said here: the caller asks `standing` after the release."""
    def names(index, record):
        return hold in (_ext(record).get('hold'), _ext(
            index.requests.get(record['request'], {})).get('hold'))

    def action():
        index = ledger.index
        found = next((r for r in _of_pair(index, ticket, type_)
                      if r['kind'] == 'decision' and _tied(index, r)
                      and names(index, r)), None)
        request = index.open_request(ticket, type_)
        if request is not None and _expired(request, effective_time(ledger)):
            request = None
        latest = {}
        for r in _of_pair(index, ticket, type_):  # the newest first
            if r['answer'] == 'approve' and (
                    r['assurance'] != 'enforced'
                    or r['seq'] in index.revoked):
                continue  # `standing` passes over it too
            if r['kind'] == 'decision' and _tied(index, r):
                latest.setdefault(r['content_id'], r['answer'])
        return Asked(OK, found['answer'] if found else '',
                     found['seq'] if found else None, request,
                     {c for c, answer in latest.items()
                      if answer == 'reject'})

    result = _locked(ledger, action)
    if isinstance(result, Asked):
        return result
    return Asked(lg.LEDGER_BUSY if result.code == lg.LEDGER_BUSY
                 else LEDGER_UNAVAILABLE, '', None, None, set())


#: `by_key`: question key -> (the latest decision that answers it, its
#: request). `blocks`: each worker's hold block that was asked about -> the
#: seq of its latest request. `refusals`: see `answers`.
Answers = namedtuple('Answers', 'code by_key blocks refusals',
                     defaults=((),))


def answers(ledger, ticket, epoch):
    """What persons answered in run `epoch` of the ticket: the decisions of
    the type `open-question-answer` that agree with their request, are
    `enforced` and not revoked. The request names the question (`ext.key`)
    and the run; the decision itself cannot change them. With it every hold
    block (`ext.block`) of the run that a request was made for.

    `refusals`: the "no"s to the ticket's plan since the last "yes" that
    counts, the latest first. The first one is the "no" of `standing`; an
    older run's are in the list too. All from one look at the ledger, so a
    caller can name the highest decision it has seen."""
    def action():
        index, found = ledger.index, {}
        for r in _of_pair(index, ticket, 'open-question-answer'):
            request = index.requests.get(r['request'], {})
            asked_by = _ext(request)
            if (r['kind'] == 'decision' and _tied(index, r)
                    and r['assurance'] == 'enforced'
                    and r['seq'] not in index.revoked
                    and asked_by.get('epoch') == epoch
                    and isinstance(asked_by.get('key'), str)):
                found.setdefault(asked_by['key'], (r, request))
        blocks = {}
        for r in index.requests.values():
            if (r['ticket'] == ticket and r['type'] == 'open-question-answer'
                    and _ext(r).get('epoch') == epoch
                    and _ext(r).get('block')):
                blocks[r['ext']['block']] = max(
                    r['seq'], blocks.get(r['ext']['block'], 0))
        refusals = []
        for r in _of_pair(index, ticket, 'plan-approval'):
            if r['kind'] != 'decision':
                continue
            if not _tied(index, r):
                break
            if r['answer'] == 'reject':
                refusals.append((r, index.requests.get(r['request'], {})))
            elif (r['answer'] == 'approve' and r['assurance'] == 'enforced'
                    and r['seq'] not in index.revoked):
                break
        return Answers(OK, found, blocks, refusals)

    result = _locked(ledger, action)
    if isinstance(result, Answers):
        return result
    return Answers(result.code, {}, {})


# ── What a person is shown ──────────────────────────────────────────────────

OPEN, EXPIRED, SUPERSEDED, DECIDED = 'open', 'expired', 'superseded', 'decided'
#: `state`: one of the four above. `decision`: the record, when decided.
#: `rejected`: whether the latest decision for this very content is a "no".
View = namedtuple('View', 'request state decision rejected')


def _view(ledger, request):
    index, rid = ledger.index, request['request']
    decision = index.decision_of.get(rid)
    if decision is not None:
        state = DECIDED
    elif rid in index.voids or rid in index.superseded:
        state = SUPERSEDED
    elif _expired(request, effective_time(ledger)):
        state = EXPIRED
    else:
        state = OPEN
    latest = next((r for r in _of_pair(index, request['ticket'],
                                       request['type'])
                   if r['kind'] == 'decision' and _tied(index, r)
                   and r['content_id'] == request['content_id']), None)
    return View(request, state, decision,
                latest is not None and latest['answer'] == 'reject')


def view(ledger, request_id):
    """(code, `View` or None) of one request: `OK`, `REQUEST_UNKNOWN`, or
    the ledger's code."""
    def action():
        request = ledger.index.requests.get(request_id)
        return ((REQUEST_UNKNOWN, None) if request is None
                else (OK, _view(ledger, request)))

    result = _locked(ledger, action)
    return (result.code, None) if isinstance(result, Outcome) else result


def open_requests(ledger, types):
    """(code, [`View`]) of the open requests of `types`, the oldest
    first."""
    def action():
        shown = [_view(ledger, ledger.index.requests[rid]) for pair, rid
                 in ledger.index.open_by_pair.items() if pair[1] in types]
        return OK, sorted((v for v in shown if v.state == OPEN),
                          key=lambda v: v.request['seq'])

    result = _locked(ledger, action)
    return (result.code, []) if isinstance(result, Outcome) else result


def state_of(ledger, decision, request_id):
    """(code, 'revoked', 'superseded' or 'counts') of a decision that is in
    the ledger: a revoke names it, or a newer request or a void took the
    place of its request."""
    def action():
        index = ledger.index
        return OK, ('revoked' if decision['seq'] in index.revoked else
                    'superseded' if request_id in index.superseded
                    or request_id in index.voids else 'counts')

    result = _locked(ledger, action)
    return (result.code, None) if isinstance(result, Outcome) else result


def by_client_ref(ledger, ticket, type_, client_ref, epoch):
    """(code, a person's decision of this pair with this `client_ref` in run
    `epoch` (its request's `ext.epoch`), or None): the same click once
    more."""
    def epoch_of(record):
        request = ledger.index.requests.get(record['request']) or {}
        return (request.get('ext') or {}).get('epoch')

    result = _locked(ledger, lambda: (OK, next(
        (r for r in _of_pair(ledger.index, ticket, type_)
         if r['kind'] == 'decision' and r['client_ref'] == client_ref
         and epoch_of(r) == epoch), None)))
    return (result.code, None) if isinstance(result, Outcome) else result
