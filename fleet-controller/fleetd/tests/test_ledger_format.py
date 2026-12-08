"""fleetd/ledger_format.py: the decision ledger's frozen record format.

Held here:

1. One example of every record kind builds, serialises, parses, validates
   and hashes to the same value.
2. The frozen fixture (`fixtures/ledger/v1-examples.jsonl`): the module's
   output for the examples is that file, byte for byte. A failure here
   means the format changed. Do not regenerate the file to make the test
   pass: a change to the format is a new version (`v: 2`), not an edit.
3. Every other byte form of a valid record is refused (N6).
4. `ext` is hashed and not validated; a field outside a kind's table, an
   unknown kind and an unknown version are refused with their own code.
5. The content id changes with the ticket, the type, the scheme and the
   content.

All ids here are made up.
"""
import hashlib
import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import ledger_format as lf  # noqa: E402

FIXTURE = (Path(__file__).resolve().parent / 'fixtures' / 'ledger'
           / 'v1-examples.jsonl')
# sha256 of the fixture file. It changes only with a new format version.
FIXTURE_SHA256 = (
    'ceaca0f9eac7d1e2a4ef9df56d8e04594638365995959f63436c91516c3e4853')

LEDGER = '0123456789abcdef0123456789abcdef'
REQUEST = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
OLD_REQUEST = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
H1 = '1' * 64
H2 = '2' * 64
H3 = '3' * 64
OPERATOR = {'id': 'U0EXAMPLE', 'team': 'T0EXAMPLE'}
PLAN_CONTENT = {
    'files': [{'path': 'tasks.md', 'size': 120, 'sha256': H1,
               'normalised': True}],
    'notes': [{'section': 'Verification Plan', 'sha256': H2},
              {'section': 'Regression Risk', 'missing': True}],
    'ticket_body': None,
}
PLAN_ID = lf.content_id('TST-1', 'plan-approval', 'plan-v1', PLAN_CONTENT)

# (kind, fields, ext) in ledger order: seq is the index.
EXAMPLES = [
    ('genesis', {
        'format': 'decision-ledger',
        'created_by': {'component': 'fleet-controller', 'version': '0.86.0'},
    }, None),
    ('request', {
        'request': REQUEST, 'ticket': 'TST-1', 'type': 'plan-approval',
        'scheme': 'plan-v1', 'content_id': PLAN_ID, 'content': PLAN_CONTENT,
        'question': 'approve-plan', 'options': ['approve', 'reject'],
        'snapshot': {'sha256': H3, 'size': 2048},
        'expires': '2026-12-11T10:00:00Z', 'generation': 3,
        'plan_id': '0123456789ab', 'position': 'STEP_2_5',
        'supersedes': OLD_REQUEST,
    }, None),
    ('decision', {
        'request': REQUEST, 'ticket': 'TST-1', 'type': 'plan-approval',
        'scheme': 'plan-v1', 'content_id': PLAN_ID, 'answer': 'approve',
        'operator': OPERATOR, 'channel': 'dashboard',
        'client_ref': 'card-0001', 'snapshot_sha256': H3,
    }, None),
    ('void', {'request': OLD_REQUEST, 'reason': 'superseded'}, None),
    ('policy', {
        'ticket': 'TST-2', 'type': 'plan-approval', 'scheme': 'plan-v1',
        'content_id': H1, 'content': {'files': [], 'notes': [],
                                      'ticket_body': None},
        'answer': 'approve', 'rule': 'auto-mode', 'generation': None,
        'position': None,
    }, None),
    ('revoke', {'decision_seq': 2, 'reason': 'operator-request',
                'operator': OPERATOR, 'channel': 'slack'}, None),
    ('repair', {'fault': 'TORN_TAIL', 'action': 'moved-torn-bytes',
                'torn_sha256': H2, 'torn_size': 77, 'operator': None}, None),
    ('segment', {'file': 'decisions-000002.jsonl',
                 'prev_file': 'decisions-000001.jsonl'}, None),
    ('seal', {'reason': 'assurance-raised',
              'anchor': {'seq': 7, 'hash': H1},
              'next_assurance': 'enforced'}, None),
    ('assurance-change', {'from': 'cooperative', 'to': 'enforced',
                          'reason': 'self-check-passed'}, None),
    ('audit-digest', {'count': 12, 'last_hash': H3,
                      'codes': {'NOT_AUTHORISED': 9, 'CLIENT_STALE': 3}},
     {'note': 'café', 'clock_back': True}),
]
BASE_TS = 1796724000  # 2026-12-08T10:00:00Z


def build_examples():
    records, prev = [], lf.ZERO_HASH
    for seq, (kind, fields, ext) in enumerate(EXAMPLES):
        record = lf.build_record(kind, seq, lf.format_ts(BASE_TS + seq),
                                 LEDGER, 'cooperative', prev, fields, ext)
        records.append(record)
        prev = record['hash']
    return records


def example(kind):
    for record in build_examples():
        if record['kind'] == kind:
            return record
    raise KeyError(kind)


def rehash(record):
    record = dict(record)
    record['hash'] = lf.record_hash(record)
    return record


class EveryKindRoundTrips(unittest.TestCase):

    def test_the_examples_cover_every_kind(self):
        self.assertEqual(sorted(k for k, _, _ in EXAMPLES), sorted(lf.KINDS))
        self.assertEqual(len(lf.KINDS), 11)

    def test_build_serialise_parse_validate_hash(self):
        for record in build_examples():
            with self.subTest(kind=record['kind']):
                line = lf.encode_line(record)
                self.assertTrue(line.endswith(b'\n'))
                self.assertNotIn(b'\n', line[:-1])
                line.decode('ascii')
                parsed = lf.parse_line(line[:-1])
                self.assertEqual(parsed, record)
                self.assertEqual(lf.canonical(parsed) + b'\n', line)
                self.assertEqual(lf.record_hash(parsed), record['hash'])

    def test_the_hash_is_domain_separated_and_full_length(self):
        record = example('void')
        body = {k: v for k, v in record.items() if k != 'hash'}
        expected = hashlib.sha256(b'ledger-record-v1\x00'
                                  + lf.canonical(body)).hexdigest()
        self.assertEqual(record['hash'], expected)
        self.assertEqual(len(record['hash']), 64)
        self.assertNotEqual(record['hash'],
                            hashlib.sha256(lf.canonical(body)).hexdigest())

    def test_chain_of_the_examples(self):
        records = build_examples()
        self.assertEqual(records[0]['prev'], lf.ZERO_HASH)
        for before, after in zip(records, records[1:]):
            self.assertEqual(after['prev'], before['hash'])
            self.assertEqual(after['seq'], before['seq'] + 1)


class FrozenFixture(unittest.TestCase):

    def test_the_module_output_is_the_fixture_byte_for_byte(self):
        built = b''.join(lf.encode_line(r) for r in build_examples())
        self.assertEqual(
            built, FIXTURE.read_bytes(),
            'The record format changed. That needs a new format version, '
            'not a new fixture.')

    def test_the_fixture_itself_did_not_change(self):
        self.assertEqual(hashlib.sha256(FIXTURE.read_bytes()).hexdigest(),
                         FIXTURE_SHA256)

    def test_every_fixture_line_parses_and_carries_its_hash(self):
        lines = FIXTURE.read_bytes().split(b'\n')
        self.assertEqual(lines[-1], b'')
        kinds = []
        for line in lines[:-1]:
            record = lf.parse_line(line)
            self.assertEqual(lf.record_hash(record), record['hash'])
            kinds.append(record['kind'])
        self.assertEqual(sorted(kinds), sorted(lf.KINDS))

    def test_frozen_vectors(self):
        # Independent of the fixture file: three values written down.
        self.assertEqual(lf.canonical({'b': [1, True, None], 'a': 'x'}),
                         b'{"a":"x","b":[1,true,null]}')
        self.assertEqual(
            lf.encode_head(LEDGER, 5, H1),
            b'{"hash":"' + H1.encode() + b'","ledger":"' + LEDGER.encode()
            + b'","seq":5}')
        self.assertEqual(
            lf.content_id('TST-1', 'plan-approval', 'plan-v1', {'a': 1}),
            hashlib.sha256(
                b'content-id-v1\x00{"content":{"a":1},"scheme":"plan-v1",'
                b'"ticket":"TST-1","type":"plan-approval"}').hexdigest())
        self.assertEqual(lf.format_ts(BASE_TS), '2026-12-08T10:00:00Z')


class NotCanonical(unittest.TestCase):
    """N6: the same JSON value in another byte form."""

    def setUp(self):
        self.record = example('void')
        self.line = lf.canonical(self.record)

    def refused(self, data, code=lf.NOT_CANONICAL):
        with self.assertRaises(lf.FormatError) as caught:
            lf.parse_line(data)
        self.assertEqual(caught.exception.code, code)
        return caught.exception

    def test_the_canonical_line_is_accepted(self):
        self.assertEqual(lf.parse_line(self.line), self.record)

    def test_another_key_order(self):
        keys = list(reversed(sorted(self.record)))
        text = json.dumps({k: self.record[k] for k in keys},
                          separators=(',', ':'))
        self.assertEqual(json.loads(text), self.record)
        self.refused(text.encode())

    def test_spaces(self):
        self.refused(json.dumps(self.record, sort_keys=True).encode())
        self.refused(self.line + b' ')
        self.refused(b' ' + self.line)

    def test_a_trailing_newline(self):
        self.refused(self.line + b'\n')

    def test_a_duplicate_key(self):
        doubled = self.line[:-1] + b',"v":1}'
        self.assertEqual(json.loads(doubled), self.record)
        self.refused(doubled)

    def test_a_float_form(self):
        for form in (b'1.0', b'1e0', b'1E0', b'-0.0'):
            self.refused(self.line.replace(b'"v":1', b'"v":' + form))

    def test_nan_and_infinity(self):
        for form in (b'NaN', b'Infinity', b'-Infinity'):
            self.refused(self.line.replace(b'"v":1', b'"v":' + form))

    def test_an_integer_outside_the_range(self):
        for number in (2 ** 53 + 1, -(2 ** 53) - 1, 10 ** 40):
            self.refused(self.line.replace(
                b'"seq":3', b'"seq":' + str(number).encode()))
        with self.assertRaises(lf.FormatError):
            lf.canonical({'n': 2 ** 53 + 1})
        self.assertEqual(lf.canonical({'n': 2 ** 53}),
                         b'{"n":9007199254740992}')

    def test_minus_zero_and_a_leading_plus(self):
        self.refused(self.line.replace(b'"seq":3', b'"seq":-0'))
        self.refused(self.line.replace(b'"seq":3', b'"seq":+3'))

    def test_a_lone_surrogate(self):
        self.refused(self.line[:-1] + b',"ext":{"x":"\\ud800"}}')
        with self.assertRaises(lf.FormatError):
            lf.canonical({'x': '\ud800'})

    def test_another_escape_of_the_same_character(self):
        good = rehash(dict(self.record, ext={'x': 'café/'}))
        line = lf.canonical(good)
        self.assertIn(b'caf\\u00e9/', line)
        self.assertEqual(lf.parse_line(line), good)
        self.refused(line.replace(b'\\u00e9', b'\\u00E9'))
        self.refused(line.replace(b'caf\\u00e9/', b'caf\\u00e9\\/'))
        raw = line.replace(b'\\u00e9', 'é'.encode('utf-8'))
        self.assertTrue(self.refused(raw).unparseable)

    def test_not_an_object_and_not_json(self):
        self.refused(b'[1,2]')
        self.refused(b'"text"')
        self.assertTrue(self.refused(b'{"v":1,"seq"').unparseable)
        self.assertTrue(self.refused(b'').unparseable)

    def test_an_astral_character_round_trips(self):
        good = rehash(dict(self.record, ext={'x': '\U0001f600'}))
        line = lf.canonical(good)
        self.assertIn(b'\\ud83d\\ude00', line)
        self.assertEqual(lf.parse_line(line), good)

    def test_a_value_that_is_not_json(self):
        for value in (1.5, float('nan'), b'bytes', {1: 'x'}, (1, 2),
                      {'x': object()}):
            with self.assertRaises(lf.FormatError) as caught:
                lf.canonical({'v': value})
            self.assertEqual(caught.exception.code, lf.NOT_CANONICAL)

    def test_a_line_over_the_size_limit(self):
        big = dict(self.record, ext={'x': 'a' * lf.MAX_RECORD_BYTES})
        with self.assertRaises(lf.FormatError) as caught:
            lf.encode_line(rehash(big))
        self.assertEqual(caught.exception.code, lf.RECORD_TOO_LARGE)
        self.refused(b'{"x":"' + b'a' * lf.MAX_RECORD_BYTES + b'"}',
                     lf.RECORD_TOO_LARGE)


class Tables(unittest.TestCase):

    def code_of(self, record):
        with self.assertRaises(lf.FormatError) as caught:
            lf.validate_record(record)
        return caught.exception.code

    def test_ext_is_hashed_and_not_validated(self):
        plain = example('void')
        with_ext = rehash(dict(plain, ext={'later_phase': {'any': [1, 'x']},
                                           'clock_back': True}))
        lf.validate_record(with_ext)
        self.assertEqual(lf.parse_line(lf.canonical(with_ext)), with_ext)
        self.assertNotEqual(with_ext['hash'], plain['hash'])
        other = rehash(dict(plain, ext={'later_phase': {'any': [2, 'x']},
                                        'clock_back': True}))
        self.assertNotEqual(other['hash'], with_ext['hash'])
        changed = dict(with_ext, ext={'later_phase': 0})
        with self.assertRaises(lf.FormatError) as caught:
            lf.check_hash(changed)
        self.assertEqual(caught.exception.code, lf.HASH_MISMATCH)

    def test_ext_must_be_an_object(self):
        self.assertEqual(self.code_of(dict(example('void'), ext=[1])),
                         lf.BAD_FIELD)

    def test_a_field_outside_the_table(self):
        self.assertEqual(self.code_of(dict(example('void'), note='x')),
                         lf.UNKNOWN_FIELD)
        # A field of another kind is outside this kind's table too.
        self.assertEqual(self.code_of(dict(example('void'), ticket='TST-1')),
                         lf.UNKNOWN_FIELD)

    def test_an_unknown_kind(self):
        self.assertEqual(self.code_of(dict(example('void'), kind='note')),
                         lf.UNKNOWN_KIND)
        self.assertEqual(self.code_of(dict(example('void'), kind=None)),
                         lf.UNKNOWN_KIND)

    def test_an_unknown_version_is_told_before_anything_else(self):
        for version in (2, 0, '1', True, None):
            record = dict(example('void'), v=version, kind='from-the-future',
                          brand_new_field=1)
            self.assertEqual(self.code_of(record), lf.UNKNOWN_VERSION)
        record = dict(example('void'))
        del record['v']
        self.assertEqual(self.code_of(record), lf.UNKNOWN_VERSION)

    def test_every_field_of_every_kind_is_required(self):
        for record in build_examples():
            for name in record:
                if name in ('v', 'kind', 'ext'):
                    continue
                with self.subTest(kind=record['kind'], field=name):
                    short = dict(record)
                    del short[name]
                    self.assertEqual(self.code_of(short), lf.BAD_FIELD)

    def test_wrong_values(self):
        cases = [
            ('void', {'reason': 'because'}),
            ('void', {'request': 'A' * 32}),
            ('void', {'request': 'a' * 31}),
            ('void', {'seq': -1}),
            ('void', {'seq': True}),
            ('void', {'seq': 0}),
            ('void', {'ts': '2026-12-08 10:00:00'}),
            ('void', {'ts': '2026-02-30T10:00:00Z'}),
            ('void', {'ts': '2026-12-08T10:00:00+00:00'}),
            ('void', {'assurance': 'trusted'}),
            ('void', {'ledger': LEDGER.upper()}),
            ('void', {'prev': 'f' * 63}),
            ('void', {'hash': 'f' * 40}),
            ('genesis', {'seq': 1}),
            ('genesis', {'prev': H1}),
            ('genesis', {'format': 'other-ledger'}),
            ('genesis', {'created_by': 'fleet-controller 0.86.0'}),
            ('request', {'type': 'approve-everything'}),
            ('request', {'options': []}),
            ('request', {'options': ['approve', 'approve']}),
            ('request', {'options': ['Approve']}),
            ('request', {'options': ['a' * 33]}),
            ('request', {'options': 'approve'}),
            ('request', {'snapshot': {'sha256': H1}}),
            ('request', {'snapshot': {'sha256': H1, 'size': 1,
                                      'truncated': False}}),
            ('request', {'content': []}),
            ('request', {'content_id': H1[:16]}),
            ('request', {'generation': '3'}),
            ('request', {'supersedes': ''}),
            ('request', {'ticket': ''}),
            ('request', {'ticket': 'TST 1'}),
            ('request', {'scheme': 'Plan-V1'}),
            ('decision', {'channel': 'email'}),
            ('decision', {'answer': 'yes please'}),
            ('decision', {'operator': 'U0EXAMPLE'}),
            ('decision', {'operator': {'id': 'U0EXAMPLE'}}),
            ('decision', {'operator': {'id': 'U0EXAMPLE', 'team': 'T',
                                       'name': 'x'}}),
            ('decision', {'operator': {'id': 'a b', 'team': 'T'}}),
            ('decision', {'operator': {'id': 'x' * 65, 'team': 'T'}}),
            ('decision', {'operator': {'id': 'café', 'team': 'T'}}),
            ('decision', {'snapshot_sha256': None}),
            ('segment', {'file': 'decisions-2.jsonl'}),
            ('segment', {'file': '../decisions-000002.jsonl'}),
            ('seal', {'anchor': {'seq': 1}}),
            ('assurance-change', {'to': 'root'}),
            ('audit-digest', {'codes': {'lower': 1}}),
            ('audit-digest', {'codes': {'CODE': -1}}),
            ('repair', {'fault': 'torn tail'}),
            ('revoke', {'decision_seq': 1.0}),
        ]
        for kind, change in cases:
            with self.subTest(kind=kind, change=change):
                self.assertEqual(self.code_of(dict(example(kind), **change)),
                                 lf.BAD_FIELD)

    def test_null_is_allowed_only_where_the_table_says(self):
        request = example('request')
        for name in ('generation', 'plan_id', 'position', 'supersedes'):
            lf.validate_record(dict(request, **{name: None}))
        for name in ('request', 'ticket', 'content', 'question', 'options',
                     'snapshot', 'expires', 'content_id', 'scheme', 'type'):
            self.assertEqual(self.code_of(dict(request, **{name: None})),
                             lf.BAD_FIELD)
        lf.validate_record(dict(example('decision'), client_ref=None))

    def test_every_type_channel_and_void_reason(self):
        for type_ in lf.TYPES:
            lf.validate_record(dict(example('request'), type=type_))
        for channel in lf.CHANNELS:
            lf.validate_record(dict(example('decision'), channel=channel))
        for reason in lf.VOID_REASONS:
            lf.validate_record(dict(example('void'), reason=reason))
        self.assertEqual(len(lf.TYPES), 10)
        self.assertEqual(lf.CHANNELS,
                         ('slack', 'dashboard', 'terminal', 'policy'))
        self.assertEqual(lf.ASSURANCE, ('cooperative', 'enforced'))

    def test_build_record_refuses_an_envelope_field_as_a_kind_field(self):
        for name in ('hash', 'seq', 'v', 'ext'):
            with self.assertRaises(lf.FormatError) as caught:
                lf.build_record('void', 3, lf.format_ts(BASE_TS), LEDGER,
                                'cooperative', H1,
                                {'request': REQUEST, 'reason': 'expired',
                                 name: 1})
            self.assertEqual(caught.exception.code, lf.UNKNOWN_FIELD)

    def test_a_changed_byte_is_a_hash_mismatch(self):
        record = example('decision')
        with self.assertRaises(lf.FormatError) as caught:
            lf.parse_line(lf.canonical(dict(record, ticket='TST-9')))
        self.assertEqual(caught.exception.code, lf.HASH_MISMATCH)


class Head(unittest.TestCase):

    def test_round_trip(self):
        data = lf.encode_head(LEDGER, 7, H2)
        self.assertEqual(lf.parse_head(data),
                         {'ledger': LEDGER, 'seq': 7, 'hash': H2})

    def test_nothing_else_is_allowed(self):
        data = lf.encode_head(LEDGER, 7, H2)
        bad = [
            data + b'\n',
            b'',
            data[:-1] + b',"next_request_no":4}',
            lf.canonical({'ledger': LEDGER, 'seq': 7}),
            lf.canonical({'ledger': LEDGER, 'seq': -1, 'hash': H2}),
            lf.canonical({'ledger': LEDGER, 'seq': 7, 'hash': 'x'}),
            json.dumps({'ledger': LEDGER, 'seq': 7, 'hash': H2}).encode(),
        ]
        for item in bad:
            with self.subTest(item=item[:40]):
                with self.assertRaises(lf.FormatError):
                    lf.parse_head(item)


class ContentId(unittest.TestCase):

    def test_it_changes_with_each_part(self):
        base = lf.content_id('TST-1', 'plan-approval', 'plan-v1', {'a': 1})
        self.assertEqual(len(base), 64)
        others = {
            lf.content_id('TST-2', 'plan-approval', 'plan-v1', {'a': 1}),
            lf.content_id('TST-1', 'merge', 'plan-v1', {'a': 1}),
            lf.content_id('TST-1', 'plan-approval', 'plan-v2', {'a': 1}),
            lf.content_id('TST-1', 'plan-approval', 'plan-v1', {'a': 2}),
        }
        self.assertEqual(len(others), 4)
        self.assertNotIn(base, others)

    def test_key_order_of_the_content_does_not_matter(self):
        self.assertEqual(
            lf.content_id('TST-1', 'merge', 'merge-v1', {'a': 1, 'b': 2}),
            lf.content_id('TST-1', 'merge', 'merge-v1', {'b': 2, 'a': 1}))

    def test_it_is_not_a_record_hash_of_the_same_bytes(self):
        body = {'ticket': 'TST-1', 'type': 'merge', 'scheme': 'merge-v1',
                'content': {}}
        self.assertNotEqual(lf.content_id('TST-1', 'merge', 'merge-v1', {}),
                            lf.record_hash(body))

    def test_bad_parts_are_refused(self):
        for args in (('', 'merge', 'merge-v1', {}),
                     ('TST-1', 'unknown-type', 'merge-v1', {}),
                     ('TST-1', 'merge', 'Merge', {}),
                     ('TST-1', 'merge', 'merge-v1', [1]),
                     ('TST-1', 'merge', 'merge-v1', {'x': 1.5})):
            with self.subTest(args=args):
                with self.assertRaises(lf.FormatError):
                    lf.content_id(*args)


class Timestamps(unittest.TestCase):

    def test_round_trip(self):
        for epoch in (0, 1, BASE_TS, 253402300799):
            self.assertEqual(lf.parse_ts(lf.format_ts(epoch)), epoch)

    def test_refused_forms(self):
        for text in ('2026-12-08T10:00:00', '2026-12-08T10:00:00.000Z',
                     '2026-13-01T00:00:00Z', '2026-12-08T24:00:00Z',
                     '2026-12-08t10:00:00z', ' 2026-12-08T10:00:00Z',
                     '2026-12-08T10:00:00Z\n', 20261208, None):
            with self.subTest(text=text):
                with self.assertRaises(lf.FormatError):
                    lf.parse_ts(text)
        for value in (1.5, True, -1, '0'):
            with self.assertRaises(lf.FormatError):
                lf.format_ts(value)


if __name__ == '__main__':
    unittest.main()
