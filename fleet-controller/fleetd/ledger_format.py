"""The decision ledger's record format, version 1. Frozen.

This module is the whole on-disk format of the decision ledger
(decision-ledger, programme Phase 8): the canonical byte form, the two
hashes, the envelope, the field table of every record kind and the head
file. `fleetd/tests/fixtures/ledger/v1-examples.jsonl` holds at least one
record of each kind; a test fails when this module's output for it
changes by one byte, and another test holds every table and pattern of
this module as a literal. A change here is a new format version, not an
edit.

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
The head file is the canonical bytes of {"v", "ledger", "seq", "hash"}
and nothing else, not even a newline. It has its own version, 1.

Two layers. This module is the format layer: the shape of every field.
`type`, `channel` and a void's `reason` are checked as lower-case words,
never against a list, so a word a later release adds does not fault a
ledger an older reader opens. The known words (`TYPES`, `CHANNELS`,
`VOID_REASONS`) are for the rule layer above, which holds a writer to
them. A reader tells the kinds apart by `kind` alone.
"""
import calendar
import hashlib
import json
import re
import time

VERSION = 1
HEAD_VERSION = 1
FORMAT_NAME = 'decision-ledger'
RECORD_DOMAIN = b'ledger-record-v1\x00'
CONTENT_DOMAIN = b'content-id-v1\x00'
INT_LIMIT = 2 ** 53
ZERO_HASH = '0' * 64
# One record, with its newline, is never longer than this.
MAX_RECORD_BYTES = 1024 * 1024
MAX_OPTIONS = 16
MAX_DEPTH = 32

# Reason codes of this module.
NOT_CANONICAL = 'NOT_CANONICAL'
UNKNOWN_VERSION = 'UNKNOWN_VERSION'
UNKNOWN_KIND = 'UNKNOWN_KIND'
UNKNOWN_FIELD = 'UNKNOWN_FIELD'
BAD_FIELD = 'BAD_FIELD'
HASH_MISMATCH = 'HASH_MISMATCH'
CONTENT_ID_MISMATCH = 'CONTENT_ID_MISMATCH'
RECORD_TOO_LARGE = 'RECORD_TOO_LARGE'

# The one closed list of the format.
ASSURANCE = ('cooperative', 'enforced')

# Known words, for the rule layer. The format does not check them.
TYPES = (
    'plan-approval', 'regression-risk-ack', 'open-question-answer',
    'adr-acceptance', 'merge', 'epic-acceptance-start',
    'epic-acceptance-pass', 'directive-change', 'reject', 'cancel',
)
CHANNELS = ('slack', 'dashboard', 'terminal', 'policy')
VOID_REASONS = ('superseded', 'expired', 'cancelled',
                'generation-superseded', 'restored')
# The one channel word the format itself knows: no person decided.
POLICY_CHANNEL = 'policy'

# Every pattern of the format, by the name the tables use.
PATTERNS = {
    'hex32': r'[0-9a-f]{32}\Z',
    'hex64': r'[0-9a-f]{64}\Z',
    'ts': r'[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\Z',
    'answer': r'[a-z0-9-]{1,32}\Z',
    'word': r'[a-z][a-z0-9-]{0,63}\Z',
    'scheme': r'[a-z][a-z0-9-]{0,31}\Z',
    'code': r'[A-Z][A-Z0-9_]{0,63}\Z',
    'ticket': r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z',
    'opaque': r'[\x21-\x7e]{1,255}\Z',
    'text': r'[\x20-\x7e]{1,128}\Z',
    'file': r'decisions-[0-9]{6}\.jsonl\Z',
}
_COMPILED = {name: re.compile(source) for name, source in PATTERNS.items()}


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
    if depth > MAX_DEPTH:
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
    _CHECKS['ticket']('ticket', ticket)
    _CHECKS['word']('type', type_)
    _CHECKS['scheme']('scheme', scheme)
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
    if not isinstance(text, str) or not _COMPILED['ts'].match(text):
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


def _match(pattern_name, what):
    pattern = _COMPILED[pattern_name]

    def check(name, value):
        if not isinstance(value, str) or not pattern.match(value):
            _bad(name, what)
    return check


def _assurance(name, value):
    if not isinstance(value, str) or value not in ASSURANCE:
        _bad(name, 'not one of ' + ', '.join(ASSURANCE))


def _count(name, value):
    if not _is_int(value) or not 0 <= value <= INT_LIMIT:
        _bad(name, 'not an integer from 0')


def _object(name, value):
    if not isinstance(value, dict):
        _bad(name, 'not an object')


def _timestamp(name, value):
    try:
        parse_ts(value)
    except FormatError as exc:
        _bad(name, exc.detail)


def _format_name(name, value):
    if value != FORMAT_NAME:
        _bad(name, f'not {FORMAT_NAME!r}')


def _options(name, value):
    if not isinstance(value, list) or not 1 <= len(value) <= MAX_OPTIONS:
        _bad(name, f'not a list of 1 to {MAX_OPTIONS} answers')
    for item in value:
        _CHECKS['answer'](name, item)
    if len(set(value)) != len(value):
        _bad(name, 'an answer twice')


def _codes(name, value):
    _object(name, value)
    for code, count in value.items():
        _CHECKS['code'](f'{name} key', code)
        _count(f'{name}.{code}', count)


def _by_hand(name, value):
    """`v` and `kind`: checked first, by the caller itself."""


# A table names a field's type by a word of `_CHECKS` or of `OBJECTS`. A
# trailing `?` means the field may hold null. It may never be left out.
_CHECKS = {
    'hex32': _match('hex32', 'not 32 lower-case hex'),
    'hex64': _match('hex64', 'not 64 lower-case hex'),
    'answer': _match('answer', 'not an answer word'),
    'word': _match('word', 'not a lower-case word'),
    'scheme': _match('scheme', 'not a scheme name'),
    'code': _match('code', 'not a reason code'),
    'ticket': _match('ticket', 'not a ticket id'),
    'opaque': _match('opaque', 'not an opaque ASCII id of at most 255'),
    'text': _match('text', 'not printable ASCII of at most 128'),
    'file': _match('file', 'not a ledger file name'),
    'assurance': _assurance,
    'timestamp': _timestamp,
    'count': _count,
    'object': _object,
    'format': _format_name,
    'options': _options,
    'codes': _codes,
    'version': _by_hand,
    'kind': _by_hand,
}

# Objects with exactly these fields.
OBJECTS = {
    'operator': {'id': 'opaque', 'team': 'opaque?'},
    'snapshot': {'sha256': 'hex64', 'size': 'count'},
    'anchor': {'seq': 'count', 'hash': 'hex64'},
    'created_by': {'component': 'word', 'version': 'text'},
}

ENVELOPE = {
    'v': 'version',
    'seq': 'count',
    'kind': 'kind',
    'ts': 'timestamp',
    'ledger': 'hex32',
    'assurance': 'assurance',
    'prev': 'hex64',
    'hash': 'hex64',
}

# Every field of a kind is required. `ext` is the one optional field, in
# every kind. Whether a decision type needs a field that may be null
# here (an expiry, a snapshot) is for the rule layer.
#
# `ext` keys that start with `_` belong to the writer (`_clock_back`).
# The writer refuses such a key from a caller; a reader accepts any
# `ext`, so this is a rule of the writer and not of the format check.
KINDS = {
    'genesis': {
        'format': 'format',
        'created_by': 'created_by',
    },
    'request': {
        'request': 'hex32',
        'ticket': 'ticket',
        'type': 'word',
        'scheme': 'scheme',
        'content_id': 'hex64',
        'content': 'object',
        'question': 'word',
        'options': 'options',
        'snapshot': 'snapshot?',
        'expires': 'timestamp?',
        'generation': 'count?',
        'plan_id': 'text?',
        'position': 'text?',
        'supersedes': 'hex32?',
    },
    'decision': {
        'request': 'hex32',
        'ticket': 'ticket',
        'type': 'word',
        'scheme': 'scheme',
        'content_id': 'hex64',
        'answer': 'answer',
        'operator': 'operator',
        'channel': 'word',
        'client_ref': 'text?',
        'snapshot_sha256': 'hex64?',
    },
    'void': {
        'request': 'hex32',
        'reason': 'word',
    },
    'policy': {
        'ticket': 'ticket',
        'type': 'word',
        'scheme': 'scheme',
        'content_id': 'hex64',
        'content': 'object',
        'answer': 'answer',
        'rule': 'word',
        'generation': 'count?',
        'position': 'text?',
    },
    'revoke': {
        'decision_seq': 'count',
        'reason': 'word',
        'operator': 'operator?',
        'channel': 'word',
    },
    'repair': {
        'fault': 'code',
        'action': 'word',
        'torn_sha256': 'hex64?',
        'torn_size': 'count?',
        'operator': 'operator?',
    },
    'segment': {
        'file': 'file',
        'prev_file': 'file',
    },
    'seal': {
        'reason': 'word',
        'anchor': 'anchor',
        'next_assurance': 'assurance',
    },
    'assurance-change': {
        'from': 'assurance',
        'to': 'assurance',
        'reason': 'word',
    },
    'audit-digest': {
        'count': 'count',
        'last_hash': 'hex64',
        'codes': 'codes',
    },
    # A fact of a later phase that needs no kind of its own. What it says
    # is in `ext`. A reader passes over a topic it does not know.
    'note': {
        'topic': 'word',
    },
}

HEAD_FIELDS = {'v': 'version', 'ledger': 'hex32', 'seq': 'count',
               'hash': 'hex64'}


def _check(spec, name, value):
    nullable = spec.endswith('?')
    if nullable:
        spec = spec[:-1]
        if value is None:
            return
    if spec in OBJECTS:
        _exact(name, value, OBJECTS[spec])
    else:
        _CHECKS[spec](name, value)


def _exact(name, value, fields):
    """An object with exactly these fields, each checked."""
    _object(name, value)
    if set(value) != set(fields):
        _bad(name, 'fields must be exactly ' + ', '.join(sorted(fields)))
    for field, spec in fields.items():
        _check(spec, f'{name}.{field}', value[field])


def _cross_field_rules(kind, record):
    """The rules between two fields of one record."""
    if kind == 'decision' and record['channel'] == POLICY_CHANNEL:
        _bad('channel', 'a decision by policy is the policy kind')
    if kind == 'revoke' and ((record['operator'] is None)
                             != (record['channel'] == POLICY_CHANNEL)):
        _bad('operator', 'null with the policy channel and with no other')
    if kind in ('request', 'policy'):
        expected = content_id(record['ticket'], record['type'],
                              record['scheme'], record['content'])
        if record['content_id'] != expected:
            raise FormatError(CONTENT_ID_MISMATCH,
                              'content_id is not the id of ticket, type, '
                              'scheme and content')


def validate_record(record):
    """Check a parsed record against the envelope and its kind's table.

    The order is fixed: the version (UNKNOWN_VERSION), the kind
    (UNKNOWN_KIND), fields outside the table (UNKNOWN_FIELD), a missing
    field or a wrong value (BAD_FIELD), then the rules between two
    fields (BAD_FIELD, CONTENT_ID_MISMATCH). The hash is not compared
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
    for name, spec in table.items():
        if name not in record:
            raise FormatError(BAD_FIELD, f'{name}: missing')
        _check(spec, name, record[name])
    if 'ext' in record:
        _object('ext', record['ext'])
    if (kind == 'genesis') != (record['seq'] == 0):
        raise FormatError(BAD_FIELD,
                          'seq: 0 is the genesis record and no other')
    if kind == 'genesis' and record['prev'] != ZERO_HASH:
        raise FormatError(BAD_FIELD, 'prev: not zeros in the genesis record')
    _cross_field_rules(kind, record)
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


# ── The head file ───────────────────────────────────────────────────────────

def head_fields(ledger, seq, hash_):
    return {'v': HEAD_VERSION, 'ledger': ledger, 'seq': seq, 'hash': hash_}


def _head_checked(head):
    version = head.get('v')
    if not _is_int(version) or version != HEAD_VERSION:
        raise FormatError(UNKNOWN_VERSION, f'head v is {version!r}')
    _exact('head', head, HEAD_FIELDS)
    return head


def encode_head(ledger, seq, hash_):
    """The bytes of the head file."""
    return canonical(_head_checked(head_fields(ledger, seq, hash_)))


def parse_head(data):
    """Parse the head file's bytes. Anything else in it is refused.

    A head of another version is UNKNOWN_VERSION, told before any other
    check, as for a record.
    """
    return _head_checked(parse_canonical(data))
