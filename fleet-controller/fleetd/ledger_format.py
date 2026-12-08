"""The decision ledger's record format, version 1. Frozen.

This module is the whole on-disk format of the decision ledger
(decision-ledger, programme Phase 8): the canonical byte form, the two
hashes, the envelope, the field table of every record kind and the head
file. `fleetd/tests/fixtures/ledger/v1-examples.jsonl` holds one record of
each kind; a test fails when this module's output for it changes by one
byte. A change here is a new format version, not an edit.

It reads and writes no file and imports nothing of fleetd. Nothing in
production imports it yet: the first writer is a later phase.

Canonical bytes
    `json.dumps(value, sort_keys=True, separators=(',', ':'),
    ensure_ascii=True)`, as ASCII. Keys sort by Unicode code point (what
    Python's `sort_keys` does). Values are strings, integers within
    ±2^53, booleans, null, lists and objects with string keys. No float.

Hashes (SHA-256, 64 lower-case hex, never shortened)
    record hash = sha256(b"ledger-record-v1\\0" + canonical(record
                  without "hash"))
    content id  = sha256(b"content-id-v1\\0" + canonical({"ticket",
                  "type", "scheme", "content"}))

A line in a ledger file is the canonical bytes of one record plus "\\n".
The head file is the canonical bytes of {"ledger", "seq", "hash"} and
nothing else, not even a newline.
"""
import calendar
import hashlib
import json
import re
import time

VERSION = 1
FORMAT_NAME = 'decision-ledger'
RECORD_DOMAIN = b'ledger-record-v1\x00'
CONTENT_DOMAIN = b'content-id-v1\x00'
INT_LIMIT = 2 ** 53
ZERO_HASH = '0' * 64
# One record, with its newline, is never longer than this.
MAX_RECORD_BYTES = 1024 * 1024
MAX_OPTIONS = 16

# Reason codes of this module.
NOT_CANONICAL = 'NOT_CANONICAL'
UNKNOWN_VERSION = 'UNKNOWN_VERSION'
UNKNOWN_KIND = 'UNKNOWN_KIND'
UNKNOWN_FIELD = 'UNKNOWN_FIELD'
BAD_FIELD = 'BAD_FIELD'
HASH_MISMATCH = 'HASH_MISMATCH'
RECORD_TOO_LARGE = 'RECORD_TOO_LARGE'

ASSURANCE = ('cooperative', 'enforced')
TYPES = (
    'plan-approval', 'regression-risk-ack', 'open-question-answer',
    'adr-acceptance', 'merge', 'epic-acceptance-start',
    'epic-acceptance-pass', 'directive-change', 'reject', 'cancel',
)
CHANNELS = ('slack', 'dashboard', 'terminal', 'policy')
VOID_REASONS = ('superseded', 'expired', 'cancelled',
                'generation-superseded', 'restored')

_HEX32 = re.compile(r'[0-9a-f]{32}\Z')
_HEX64 = re.compile(r'[0-9a-f]{64}\Z')
_TS = re.compile(r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\Z')
_ANSWER = re.compile(r'[a-z0-9-]{1,32}\Z')
_TOKEN = re.compile(r'[a-z][a-z0-9-]{0,63}\Z')
_SCHEME = re.compile(r'[a-z][a-z0-9-]{0,31}\Z')
_CODE = re.compile(r'[A-Z][A-Z0-9_]{0,63}\Z')
_TICKET = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z')
_OPAQUE = re.compile(r'[\x21-\x7e]{1,64}\Z')
_TEXT = re.compile(r'[\x20-\x7e]{1,128}\Z')
_FILE = re.compile(r'decisions-[0-9]{6}\.jsonl\Z')


class FormatError(Exception):
    """A value, line or record that is not in the format.

    `code` is one of this module's reason codes. `unparseable` is True
    when the bytes are not JSON at all (the reader tells a torn last
    line by it).
    """

    def __init__(self, code, detail='', unparseable=False):
        super().__init__(f'{code}: {detail}' if detail else code)
        self.code = code
        self.detail = detail
        self.unparseable = unparseable


# ── Canonical bytes ─────────────────────────────────────────────────────────

def _check_value(value, depth=0):
    if depth > 32:
        raise FormatError(NOT_CANONICAL, 'nested too deep')
    if value is None or value is True or value is False:
        return
    if isinstance(value, int):
        if not -INT_LIMIT <= value <= INT_LIMIT:
            raise FormatError(NOT_CANONICAL, 'integer outside ±2^53')
        return
    if isinstance(value, str):
        try:
            value.encode('utf-8')
        except UnicodeEncodeError:
            raise FormatError(NOT_CANONICAL, 'string with a lone surrogate')
        return
    if isinstance(value, list):
        for item in value:
            _check_value(item, depth + 1)
        return
    if isinstance(value, dict):
        for key, item in value.items():
            if not isinstance(key, str):
                raise FormatError(NOT_CANONICAL, 'object key is not a string')
            _check_value(key, depth + 1)
            _check_value(item, depth + 1)
        return
    raise FormatError(NOT_CANONICAL,
                      f'value of type {type(value).__name__}')


def canonical(value):
    """The one byte form of a value. Raises FormatError(NOT_CANONICAL)."""
    _check_value(value)
    return json.dumps(value, sort_keys=True, separators=(',', ':'),
                      ensure_ascii=True).encode('ascii')


def _no_duplicates(pairs):
    out = {}
    for key, value in pairs:
        if key in out:
            raise FormatError(NOT_CANONICAL, f'duplicate key {key!r}')
        out[key] = value
    return out


def _no_float(text):
    raise FormatError(NOT_CANONICAL, f'float form {text!r}')


def _no_constant(text):
    raise FormatError(NOT_CANONICAL, f'constant {text!r}')


def _bounded_int(text):
    # The length check comes first: int() on a very long digit string is
    # slow, and refused outright by newer Pythons.
    if len(text) > 17:
        raise FormatError(NOT_CANONICAL, 'integer outside ±2^53')
    number = int(text)
    if not -INT_LIMIT <= number <= INT_LIMIT:
        raise FormatError(NOT_CANONICAL, 'integer outside ±2^53')
    return number


def parse_canonical(data):
    """Parse bytes that must be the canonical form of a JSON object.

    Rejects, with NOT_CANONICAL: a byte outside ASCII, a duplicate key, a
    float form, NaN and Infinity, an integer outside ±2^53, a lone
    surrogate, anything that is not an object, and bytes that differ from
    the canonical bytes of what they parse to (key order, spaces, another
    escape, `-0`, a trailing newline).
    """
    if not isinstance(data, (bytes, bytearray)):
        raise FormatError(NOT_CANONICAL, 'not bytes')
    data = bytes(data)
    if len(data) + 1 > MAX_RECORD_BYTES:
        raise FormatError(RECORD_TOO_LARGE, f'{len(data)} bytes')
    try:
        text = data.decode('ascii')
    except UnicodeDecodeError:
        raise FormatError(NOT_CANONICAL, 'a byte outside ASCII',
                          unparseable=True)
    try:
        value = json.loads(text, object_pairs_hook=_no_duplicates,
                           parse_float=_no_float,
                           parse_constant=_no_constant,
                           parse_int=_bounded_int)
    except FormatError:
        raise
    except (ValueError, RecursionError) as exc:
        raise FormatError(NOT_CANONICAL, f'not JSON: {exc}',
                          unparseable=True)
    if not isinstance(value, dict):
        raise FormatError(NOT_CANONICAL, 'not an object')
    if canonical(value) != data:
        raise FormatError(NOT_CANONICAL, 'bytes are not the canonical form')
    return value


# ── Hashes ──────────────────────────────────────────────────────────────────

def record_hash(record):
    """The hash of a record: over every field but `hash`."""
    if not isinstance(record, dict):
        raise FormatError(NOT_CANONICAL, 'not an object')
    body = {key: value for key, value in record.items() if key != 'hash'}
    return hashlib.sha256(RECORD_DOMAIN + canonical(body)).hexdigest()


def content_id(ticket, type_, scheme, content):
    """The id of the content of one decision type for one ticket.

    The ticket and the type are inside the hash, so byte-identical plans
    of two tickets have two ids, and one id cannot serve two types.
    """
    _ticket('ticket', ticket)
    _type('type', type_)
    _scheme('scheme', scheme)
    _object('content', content)
    body = {'ticket': ticket, 'type': type_, 'scheme': scheme,
            'content': content}
    return hashlib.sha256(CONTENT_DOMAIN + canonical(body)).hexdigest()


# ── Timestamps ──────────────────────────────────────────────────────────────

def format_ts(epoch):
    """Whole seconds since the epoch as `YYYY-MM-DDTHH:MM:SSZ` (UTC)."""
    if isinstance(epoch, bool) or not isinstance(epoch, int):
        raise FormatError(BAD_FIELD, 'time is not a whole number of seconds')
    if not 0 <= epoch <= 253402300799:
        raise FormatError(BAD_FIELD, 'time outside years 1970 to 9999')
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(epoch))


def parse_ts(text):
    """The seconds since the epoch of a timestamp in the one allowed form."""
    if not isinstance(text, str) or not _TS.match(text):
        raise FormatError(BAD_FIELD, f'timestamp form: {text!r}')
    try:
        epoch = calendar.timegm(time.strptime(text, '%Y-%m-%dT%H:%M:%SZ'))
    except ValueError:
        raise FormatError(BAD_FIELD, f'not a date: {text!r}')
    if epoch < 0 or format_ts(epoch) != text:
        raise FormatError(BAD_FIELD, f'not a date: {text!r}')
    return epoch


# ── Field checks ────────────────────────────────────────────────────────────

def _bad(name, why):
    raise FormatError(BAD_FIELD, f'{name}: {why}')


def _is_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _match(pattern, what):
    def check(name, value):
        if not isinstance(value, str) or not pattern.match(value):
            _bad(name, what)
    return check


def _one_of(choices):
    def check(name, value):
        if not isinstance(value, str) or value not in choices:
            _bad(name, 'not one of ' + ', '.join(choices))
    return check


def _or_null(check):
    def nullable(name, value):
        if value is not None:
            check(name, value)
    return nullable


def _count(name, value):
    if not _is_int(value) or not 0 <= value <= INT_LIMIT:
        _bad(name, 'not an integer from 0')


def _object(name, value):
    if not isinstance(value, dict):
        _bad(name, 'not an object')


def _exact(name, value, fields):
    """An object with exactly these fields, each checked."""
    _object(name, value)
    if set(value) != set(fields):
        _bad(name, 'fields must be exactly ' + ', '.join(sorted(fields)))
    for field, check in fields.items():
        check(f'{name}.{field}', value[field])


_hex32 = _match(_HEX32, 'not 32 lower-case hex')
_hex64 = _match(_HEX64, 'not 64 lower-case hex')
_answer = _match(_ANSWER, 'not an answer word')
_token = _match(_TOKEN, 'not a lower-case word')
_scheme = _match(_SCHEME, 'not a scheme name')
_code = _match(_CODE, 'not a reason code')
_ticket = _match(_TICKET, 'not a ticket id')
_opaque = _match(_OPAQUE, 'not an opaque ASCII id of at most 64')
_text = _match(_TEXT, 'not printable ASCII of at most 128')
_file = _match(_FILE, 'not a ledger file name')
_type = _one_of(TYPES)
_channel = _one_of(CHANNELS)
_assurance = _one_of(ASSURANCE)


def _timestamp(name, value):
    try:
        parse_ts(value)
    except FormatError as exc:
        _bad(name, exc.detail)


def _operator(name, value):
    _exact(name, value, {'id': _opaque, 'team': _opaque})


def _snapshot(name, value):
    _exact(name, value, {'sha256': _hex64, 'size': _count})


def _anchor(name, value):
    _exact(name, value, {'seq': _count, 'hash': _hex64})


def _created_by(name, value):
    _exact(name, value, {'component': _token, 'version': _text})


def _format_name(name, value):
    if value != FORMAT_NAME:
        _bad(name, f'not {FORMAT_NAME!r}')


def _options(name, value):
    if not isinstance(value, list) or not 1 <= len(value) <= MAX_OPTIONS:
        _bad(name, f'not a list of 1 to {MAX_OPTIONS} answers')
    for item in value:
        _answer(name, item)
    if len(set(value)) != len(value):
        _bad(name, 'an answer twice')


def _codes(name, value):
    _object(name, value)
    for code, count in value.items():
        _code(f'{name} key', code)
        _count(f'{name}.{code}', count)


ENVELOPE = {
    'v': None,  # checked first, by hand
    'seq': _count,
    'kind': None,  # checked second, by hand
    'ts': _timestamp,
    'ledger': _hex32,
    'assurance': _assurance,
    'prev': _hex64,
    'hash': _hex64,
}

# Every field of a kind is required. A field marked `_or_null` may hold
# null; it may not be left out. `ext` is the one optional field.
KINDS = {
    'genesis': {
        'format': _format_name,
        'created_by': _created_by,
    },
    'request': {
        'request': _hex32,
        'ticket': _ticket,
        'type': _type,
        'scheme': _scheme,
        'content_id': _hex64,
        'content': _object,
        'question': _token,
        'options': _options,
        'snapshot': _snapshot,
        'expires': _timestamp,
        'generation': _or_null(_count),
        'plan_id': _or_null(_text),
        'position': _or_null(_text),
        'supersedes': _or_null(_hex32),
    },
    'decision': {
        'request': _hex32,
        'ticket': _ticket,
        'type': _type,
        'scheme': _scheme,
        'content_id': _hex64,
        'answer': _answer,
        'operator': _operator,
        'channel': _channel,
        'client_ref': _or_null(_text),
        'snapshot_sha256': _hex64,
    },
    'void': {
        'request': _hex32,
        'reason': _one_of(VOID_REASONS),
    },
    'policy': {
        'ticket': _ticket,
        'type': _type,
        'scheme': _scheme,
        'content_id': _hex64,
        'content': _object,
        'answer': _answer,
        'rule': _token,
        'generation': _or_null(_count),
        'position': _or_null(_text),
    },
    'revoke': {
        'decision_seq': _count,
        'reason': _token,
        'operator': _operator,
        'channel': _channel,
    },
    'repair': {
        'fault': _code,
        'action': _token,
        'torn_sha256': _or_null(_hex64),
        'torn_size': _or_null(_count),
        'operator': _or_null(_operator),
    },
    'segment': {
        'file': _file,
        'prev_file': _file,
    },
    'seal': {
        'reason': _token,
        'anchor': _anchor,
        'next_assurance': _assurance,
    },
    'assurance-change': {
        'from': _assurance,
        'to': _assurance,
        'reason': _token,
    },
    'audit-digest': {
        'count': _count,
        'last_hash': _hex64,
        'codes': _codes,
    },
}

HEAD_FIELDS = {'ledger': _hex32, 'seq': _count, 'hash': _hex64}


def validate_record(record):
    """Check a parsed record against the envelope and its kind's table.

    The order is fixed: the version (UNKNOWN_VERSION), the kind
    (UNKNOWN_KIND), fields outside the table (UNKNOWN_FIELD), then a
    missing field or a wrong value (BAD_FIELD). The hash is not compared
    here; see `check_hash`.
    """
    if not isinstance(record, dict):
        raise FormatError(NOT_CANONICAL, 'not an object')
    version = record.get('v')
    if not _is_int(version) or version != VERSION:
        raise FormatError(UNKNOWN_VERSION, f'v is {version!r}')
    kind = record.get('kind')
    if not isinstance(kind, str) or kind not in KINDS:
        raise FormatError(UNKNOWN_KIND, f'kind is {kind!r}')
    table = dict(ENVELOPE)
    table.update(KINDS[kind])
    extra = sorted(set(record) - set(table) - {'ext'})
    if extra:
        raise FormatError(UNKNOWN_FIELD, ', '.join(extra))
    for name, check in table.items():
        if name not in record:
            raise FormatError(BAD_FIELD, f'{name}: missing')
        if check is not None:
            check(name, record[name])
    if 'ext' in record:
        _object('ext', record['ext'])
    if (kind == 'genesis') != (record['seq'] == 0):
        raise FormatError(BAD_FIELD,
                          'seq: 0 is the genesis record and no other')
    if kind == 'genesis' and record['prev'] != ZERO_HASH:
        raise FormatError(BAD_FIELD, 'prev: not zeros in the genesis record')
    return record


def check_hash(record):
    """Raise HASH_MISMATCH unless `hash` is the record's hash."""
    if record.get('hash') != record_hash(record):
        raise FormatError(HASH_MISMATCH, f"seq {record.get('seq')!r}")
    return record


def build_record(kind, seq, ts, ledger, assurance, prev, fields, ext=None):
    """A validated record with its hash. `fields` are the kind's fields."""
    if not isinstance(fields, dict):
        raise FormatError(BAD_FIELD, 'fields: not an object')
    clash = sorted(set(fields) & (set(ENVELOPE) | {'ext'}))
    if clash:
        raise FormatError(UNKNOWN_FIELD,
                          'envelope field given as a kind field: '
                          + ', '.join(clash))
    record = {'v': VERSION, 'seq': seq, 'kind': kind, 'ts': ts,
              'ledger': ledger, 'assurance': assurance, 'prev': prev,
              'hash': ZERO_HASH}
    record.update(fields)
    if ext is not None:
        record['ext'] = ext
    validate_record(record)
    record['hash'] = record_hash(record)
    encode_line(record)
    return record


def encode_line(record):
    """The bytes of one ledger line: canonical bytes plus a newline."""
    line = canonical(record) + b'\n'
    if len(line) > MAX_RECORD_BYTES:
        raise FormatError(RECORD_TOO_LARGE, f'{len(line)} bytes')
    return line


def parse_line(data):
    """Parse one ledger line (without its newline) into a checked record.

    Canonical form, then the tables, then the hash.
    """
    return check_hash(validate_record(parse_canonical(data)))


def encode_head(ledger, seq, hash_):
    """The bytes of the head file."""
    head = {'ledger': ledger, 'seq': seq, 'hash': hash_}
    _exact('head', head, HEAD_FIELDS)
    return canonical(head)


def parse_head(data):
    """Parse the head file's bytes. Anything else in it is refused."""
    head = parse_canonical(data)
    _exact('head', head, HEAD_FIELDS)
    return head
