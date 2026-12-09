"""The rules of the decision ledger: requests, decisions and voids.

Programme Phase 8 of the trusted control plane (decision-ledger, slice
4). `ledger.py` appends records and knows nothing of what they mean.
This module is the rule layer above it: which record may be written
when. Pure library functions over a `Ledger`.

**Nothing in production imports this module yet.** There is no route,
no setting and no operator list. Until a later phase supplies a real
`authorise`, only tests call `record_decision`.

**It is not a security boundary.** Every record is `cooperative`
(`ledger.assurance_level()`): any process of fleetd's user can write
the same records by hand.

What the format layer leaves to this one, and where it is done:

- The known words. `type` is one of `ledger_format.TYPES`, `channel` one
  of `CHANNELS` (and never `policy` for a person's decision), a void's
  `reason` one of `VOID_REASONS`.
- A decision is tied to its request. A `decision` record has no
  content, so its ticket, type, scheme, content id and snapshot hash
  are copied from the request under the lock, and `find_decision`
  passes over a decision that does not agree with its request.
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
clock is used and `ledger-clock-ahead` is logged, so one record
written under a wrong forward clock does not shorten every later
request. Limit: with no record after the expiry, a clock set back makes
the request open again.
"""
import secrets
import sys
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


def effective_time(ledger):
    """The time expiry is computed from. Call under the lock."""
    now = ledger.now()
    last = ledger.last_ts
    if last is None or last <= now:
        return now
    if last - now > CLOCK_AHEAD_BOUND_SECS:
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
                   position=None):
    """Ask for one decision. Returns an `Outcome` whose record is the
    request.

    `compute` is a function of no arguments that gives a
    `content_id.Computed` for this ticket and type (the caller binds the
    sources). It runs first; a refusal from it means no request. Its
    stored copies are written under `blobs/` before the request record.

    One request is open per (ticket, type). A new one names the open one
    in `supersedes`. A call with the same ticket, type, scheme, content
    id and generation as the open, unexpired request writes nothing and
    returns that request with `duplicate`.
    """
    if type_ not in lf.TYPES:
        return Outcome(TYPE_UNKNOWN, detail=f'{type_!r}')
    if (isinstance(ttl, bool) or not isinstance(ttl, int)
            or not 0 < ttl <= 10 * 365 * 86400):
        return Outcome(BAD_ARGUMENT, detail='ttl')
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
                     before['generation']) == (scheme, identity, generation)):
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
            'request', fields, {lg.BLOBS_KEY: sorted(computed.blobs)}))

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
                    compute):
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
    operator and answer returns the first decision with `duplicate` and
    writes nothing. Any other second call is `REQUEST_USED`.

    `CONTENT_CHANGED` writes nothing: the request stays open, and works
    again when the bytes are as they were.

    `compute` is a function of no arguments, as for `create_request`.
    """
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
            if first['operator'] == operator and first['answer'] == answer:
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
        }))

    return _locked(ledger, action)


def _tied(index, record):
    """True when a `decision` record agrees with the request it names:
    the request exists, this is its first decision, the four key fields
    and the snapshot hash are the request's, and the answer is one of
    its options. A `policy` record has no request and is tied as it
    is."""
    if record['kind'] != 'decision':
        return True
    request = index.requests.get(record['request'])
    if request is None or index.decision_of.get(record['request']) is not (
            record):
        return False
    snapshot = request['snapshot']
    return (all(record[name] == request[name]
                for name in ('ticket', 'type', 'scheme', 'content_id'))
            and record['answer'] in request['options']
            and record['snapshot_sha256'] == (
                snapshot['sha256'] if snapshot is not None else None)
            and record['seq'] > request['seq'])


def find_decision(ledger, ticket, type_, scheme, content_id, answer,
                  minimum='cooperative'):
    """The decision that stands for exactly this ticket, type, scheme
    and content id, when its answer is `answer`. Returns an `Outcome`:
    `ok` with the record, or `NO_DECISION`, or the ledger's own code
    (`LEDGER_BUSY`, `LEDGER_UNAVAILABLE`), which is never "no decision".

    Among the records for the four values the latest one wins, and it
    is returned only when its answer is the one asked for. So an
    approval followed by a rejection of the same content is not an
    approval. A record a `revoke` names is passed over. With
    `minimum='enforced'` cooperative records are passed over. A
    `decision` record that does not agree with its request stands for
    nothing: when it is the latest, the answer is `NO_DECISION`.

    `ledger` is a `Ledger` (its files are read again first) or a
    `Reader` from `ledger.open_reader`.
    """
    if minimum not in ASSURANCE_RANK:
        return Outcome(BAD_ARGUMENT, detail='minimum')

    def look(index):
        records = index.decisions.get((ticket, type_, scheme, content_id), ())
        for record in reversed(records):
            if record['seq'] in index.revoked:
                continue
            if ASSURANCE_RANK[record['assurance']] < ASSURANCE_RANK[minimum]:
                continue
            if _tied(index, record) and record['answer'] == answer:
                return Outcome(OK, record)
            return Outcome(NO_DECISION)
        return Outcome(NO_DECISION)

    if isinstance(ledger, lg.Reader):
        if ledger.fault:
            return Outcome(LEDGER_UNAVAILABLE, detail=ledger.fault)
        return look(ledger.index)
    return _locked(ledger, lambda: look(ledger.index))
