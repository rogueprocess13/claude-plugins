"""The directive model (control-recorded-facts, slice 6b-A, design revision
13; plan-6b.md 3.1, 3.2, 3.3, 3.10, 3.12 and its addendum).

Slice 6b-A is the model only, with no wiring: how two directives compare
(`directive_change_kind`), the control-side read of the epic manifest
(`read_epic_manifest`), the index's per-epic state (`effective`, `pending`,
`confirmed`) rebuilt from the ledger notes by one rule
(`directive_apply`), the new note topics and their ext checks, the epic
limit (`prune_directives`), and the facts-file values
(`CONTROL_DIRECTIVE_STATE`, `CONTROL_DIRECTIVE_CONFIRMED`).

Slice 6b-B1 (the second half of this file): the first sight compared
with the epic manifest, tightening, put-back and loosening at a later
fetch, the `directive-change` request per episode, the level-triggered
`DIRECTIVE_CHANGED` hold in the supervisor's control-hold pass, the
dispatch wait of a queued ticket, malformed fetches, parent changes, the
per-epic notices and the fetch planning of the 6a review (6A-7, 6A-8).
Slice 6b-B2: the merge skip (`Merge`), `GET /health`
`control_facts.directive` and the dashboard's status rows (`Health`).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_facts_directive_hold.py -v
"""

import json
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts as f  # noqa: E402

EPIC = 'E-1'
TID = 'WIL-7'


def _rec(present=True, branch='epic/e-1', merge='manual', uat='per-ticket'):
    if not present:
        return f.absent_directive()
    fields = {'branch': branch, 'merge_policy': merge, 'uat_policy': uat}
    return {'present': True, 'fields': fields, 'extra': {},
            'sha256': f.directive_hash(True, fields)}


def _seen(record, source=f.DIRECTIVE_FIRST, previous=None, compared=None,
          epic=EPIC, ticket=TID):
    """An `epic-directive` note's ext."""
    ext = {'epic': epic, 'ticket': ticket, 'generation': 1,
           'present': record['present'], 'fields': dict(record['fields']),
           'extra': dict(record['extra']), 'sha256': record['sha256'],
           'source': source}
    if previous is not None:
        ext['previous'] = previous
    if compared is not None:
        ext['compared'] = compared
    return ext


def _effective(record, how, epic=EPIC, **more):
    ext = {'epic': epic, 'present': record['present'],
           'fields': dict(record['fields']), 'extra': dict(record['extra']),
           'sha256': record['sha256'], 'how': how}
    ext.update(more)
    return ext


class _Ledger:
    """Feeds note records to a FactsIndex with increasing seqs."""

    def __init__(self):
        self.index = f.FactsIndex()
        self.seq = 0

    def note(self, topic, ext):
        self.seq += 1
        self.index.add({'kind': 'note', 'topic': topic, 'ext': ext,
                        'seq': self.seq})
        return self.seq

    def seen(self, record, **kw):
        return self.note(f.TOPIC_DIRECTIVE, _seen(record, **kw))

    def effective(self, record, how, **kw):
        return self.note(f.TOPIC_DIRECTIVE_EFFECTIVE,
                         _effective(record, how, **kw))

    def entry(self, epic=EPIC):
        return self.index.directive_entry(epic)

    def values(self, tid=TID, epic=EPIC):
        facts = self.index.ticket(tid)
        facts.directive = {'epic': epic}
        return self.index.directive_values(facts)


class Kind(unittest.TestCase):
    """Decision 3.1: every row of the table."""

    def test_every_row_of_the_table(self):
        absent = _rec(False)
        rows = [
            # Merge Policy
            (_rec(merge='manual'), _rec(merge='manual'), f.KIND_SAME),
            (_rec(merge='on-all-children-done'), _rec(merge='manual'),
             f.KIND_TIGHTEN),
            (_rec(merge='manual'), _rec(merge='on-all-children-done'),
             f.KIND_LOOSEN),
            # UAT Policy
            (_rec(uat='epic'), _rec(uat='per-ticket'), f.KIND_TIGHTEN),
            (_rec(uat='per-ticket'), _rec(uat='epic'), f.KIND_LOOSEN),
            # Branch: any change, empty included, is a loosening.
            (_rec(branch='epic/a'), _rec(branch='epic/b'), f.KIND_LOOSEN),
            (absent, _rec(), f.KIND_LOOSEN),       # a directive added
            (_rec(), absent, f.KIND_LOOSEN),       # a directive removed
            (absent, absent, f.KIND_SAME),
        ]
        for old, new, want in rows:
            with self.subTest(old=old['fields'], new=new['fields']):
                self.assertEqual(f.directive_change_kind(old, new), want)

    def test_an_empty_merge_policy_is_the_loosest(self):
        # The table rows "empty to a value: tighten" and "any to empty:
        # loosen", on field values (a present directive always has a
        # Merge Policy, so these are seen on records of other sources).
        empty = {'present': True, 'fields': {
            'branch': 'epic/e-1', 'merge_policy': '', 'uat_policy': 'epic'}}
        for value in f.MERGE_POLICIES:
            with self.subTest(value=value):
                some = {'present': True, 'fields': dict(
                    empty['fields'], merge_policy=value)}
                self.assertEqual(f.directive_change_kind(empty, some),
                                 f.KIND_TIGHTEN)
                self.assertEqual(f.directive_change_kind(some, empty),
                                 f.KIND_LOOSEN)

    def test_absent_equals_the_default(self):
        default = {'present': True, 'fields': {
            'branch': 'epic/e-1', 'merge_policy': 'manual',
            'uat_policy': ''}}
        self.assertEqual(f.directive_change_kind(default, _rec()),
                         f.KIND_SAME)
        self.assertEqual(f.directive_change_kind(default, _rec(uat='epic')),
                         f.KIND_LOOSEN)

    def test_mixed_changes_with_one_loosening_loosen(self):
        old = _rec(merge='on-all-children-done', uat='per-ticket')
        new = _rec(merge='manual', uat='epic')       # tighten + loosen
        self.assertEqual(f.directive_change_kind(old, new), f.KIND_LOOSEN)
        both = _rec(merge='manual', uat='per-ticket')
        start = _rec(merge='on-all-children-done', uat='epic')
        self.assertEqual(f.directive_change_kind(start, both),
                         f.KIND_TIGHTEN)

    def test_unlisted_is_loosening(self):
        odd = {'present': True, 'fields': {
            'branch': 'epic/e-1', 'merge_policy': 'yolo',
            'uat_policy': 'per-ticket'}}
        self.assertEqual(f.directive_change_kind(_rec(), odd), f.KIND_LOOSEN)
        self.assertEqual(f.directive_change_kind(odd, _rec()), f.KIND_LOOSEN)
        self.assertEqual(f.directive_change_kind(None, _rec()),
                         f.KIND_LOOSEN)
        self.assertEqual(f.directive_change_kind(_rec(), {'fields': 1}),
                         f.KIND_LOOSEN)

    def test_tightening_takes_the_new_value_and_holds_nothing(self):
        led = _Ledger()
        loose = _rec(merge='on-all-children-done', uat='epic')
        led.seen(loose, compared=f.KIND_SAME)
        tight = _rec(merge='manual', uat='per-ticket')
        led.seen(tight, source=f.DIRECTIVE_CHANGED, previous=loose['sha256'])
        # The `changed` note alone: stricter than effective, no pending.
        self.assertIsNone(led.entry()['pending'])
        led.effective(tight, f.HOW_TIGHTENED, previous=loose['sha256'])
        entry = led.entry()
        self.assertEqual(entry['effective']['sha256'], tight['sha256'])
        self.assertIsNone(entry['pending'])
        self.assertFalse(entry['confirmed'])
        self.assertEqual(led.values()['merge_policy'], 'manual')

    def test_tighten_then_put_back_the_looser_value_holds_again(self):
        led = _Ledger()
        loose = _rec(merge='on-all-children-done')
        tight = _rec(merge='manual')
        led.seen(loose, compared=f.KIND_SAME)
        led.seen(tight, source=f.DIRECTIVE_CHANGED, previous=loose['sha256'])
        led.effective(tight, f.HOW_TIGHTENED)
        back = led.seen(loose, source=f.DIRECTIVE_CHANGED,
                        previous=tight['sha256'])
        pending = led.entry()['pending']
        self.assertEqual(pending['record']['sha256'], loose['sha256'])
        self.assertEqual(pending['episode_seq'], back)


class FirstSight(unittest.TestCase):
    """Decision 3.2 and the addendum, at the index (the compare itself is
    the recorder's, sub-slice B1)."""

    def test_equal_or_stricter_than_the_manifest_is_verified(self):
        for compared in (f.KIND_SAME, f.KIND_TIGHTEN):
            with self.subTest(compared=compared):
                led = _Ledger()
                led.seen(_rec(uat='epic'), compared=compared)
                entry = led.entry()
                self.assertEqual(entry['how'], f.DIRECTIVE_FIRST)
                self.assertIsNone(entry['pending'])
                got = led.values()
                self.assertEqual(got['state'], f.DIRECTIVE_VERIFIED)
                self.assertEqual(got['uat_policy'], 'epic')
                self.assertEqual(got['integration'], 'epic/e-1')
                self.assertFalse(got['confirmed'])

    def test_looser_than_the_manifest_holds(self):
        led = _Ledger()
        manifest = _rec(merge='manual')
        fetch = _rec(merge='on-all-children-done')
        opened = led.seen(fetch, compared=f.KIND_LOOSEN)
        # Before the manifest note: no effective record.
        self.assertEqual(led.values()['state'], f.DIRECTIVE_UNVERIFIED)
        led.effective(manifest, f.HOW_MANIFEST)
        entry = led.entry()
        self.assertEqual(entry['effective']['sha256'], manifest['sha256'])
        self.assertEqual(entry['pending'], {'record': fetch,
                                            'episode_seq': opened})
        got = led.values()
        self.assertEqual(got['state'], f.DIRECTIVE_VERIFIED)
        self.assertEqual(got['merge_policy'], 'manual')
        self.assertEqual(led.index.directive_pending(EPIC)['episode_seq'],
                         opened)

    def test_no_manifest_reads_as_no_directive(self):
        with tempfile.TemporaryDirectory() as root:
            record, status = f.read_epic_manifest(root, EPIC)
        self.assertEqual(status, f.MANIFEST_MISSING)
        self.assertEqual(record, f.absent_directive())
        # A good fetch against no manifest: a directive added, so looser.
        self.assertEqual(f.directive_change_kind(record, _rec()),
                         f.KIND_LOOSEN)

    def test_a_6a_first_sight_looser_than_the_manifest_is_never_verified(
            self):
        # Addendum (6A-4): a 6a-era first sight carries no `compared`. It
        # sets no effective record, so `present: false` while the manifest
        # says `manual` never becomes `verified` without a hold.
        led = _Ledger()
        led.seen(_rec(False))
        entry = led.entry()
        self.assertIsNone(entry['effective'])
        self.assertIsNone(entry['pending'])
        self.assertEqual(led.values(), {
            'state': f.DIRECTIVE_UNVERIFIED, 'merge_policy': '',
            'uat_policy': '', 'integration': '', 'confirmed': False,
            'epic': ''})
        # 6b's first good fetch compares it with the manifest (B1 writes a
        # compared first sight and the manifest note): held.
        opened = led.seen(_rec(False), compared=f.KIND_LOOSEN)
        led.effective(_rec(merge='manual'), f.HOW_MANIFEST)
        entry = led.entry()
        self.assertEqual(entry['pending']['episode_seq'], opened)
        self.assertFalse(entry['pending']['record']['present'])
        self.assertEqual(led.values()['merge_policy'], 'manual')

    def test_a_compared_first_sight_after_an_effective_one_is_passed_over(
            self):
        led = _Ledger()
        led.seen(_rec(), compared=f.KIND_SAME)
        led.seen(_rec(uat='epic'), compared=f.KIND_SAME)
        self.assertEqual(led.entry()['effective']['sha256'],
                         _rec()['sha256'])
        self.assertEqual(led.entry()['latest']['sha256'], _rec()['sha256'])


class Manifest(unittest.TestCase):
    """`read_epic_manifest`: the control-side read (decision 3.2)."""

    def setUp(self):
        self.root = tempfile.mkdtemp(prefix='epic-manifest-')
        self.addCleanup(shutil.rmtree, self.root, True)

    def write(self, data, epic=EPIC, raw=None):
        path = Path(self.root, '.ticket-auto', 'initiatives', epic, 'epic',
                    'manifest.json')
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(raw if raw is not None else json.dumps(data))
        return path

    def test_a_good_manifest(self):
        self.write({'branch': 'epic/e-1', 'merge_policy': 'manual',
                    'uat_policy': 'epic', 'children': ['WIL-7']})
        record, status = f.read_epic_manifest(self.root, EPIC)
        self.assertEqual(status, f.MANIFEST_OK)
        self.assertEqual(record, _rec(uat='epic'))

    def test_an_empty_uat_policy_is_the_default(self):
        self.write({'branch': 'epic/e-1', 'merge_policy': 'manual',
                    'uat_policy': ''})
        self.assertEqual(f.read_epic_manifest(self.root, EPIC)[0], _rec())

    def test_a_manifest_with_no_directive(self):
        self.write({'branch': '', 'merge_policy': '', 'uat_policy': '',
                    'children': []})
        self.assertEqual(f.read_epic_manifest(self.root, EPIC),
                         (f.absent_directive(), f.MANIFEST_OK))

    def test_invalid_values_read_as_no_directive(self):
        for data in ({'branch': 'epic/e-1', 'merge_policy': 'yolo',
                      'uat_policy': 'epic'},
                     {'branch': 'Bad Name', 'merge_policy': 'manual'},
                     {'branch': 'epic/e-1', 'merge_policy': 3},
                     {'branch': '', 'merge_policy': 'manual'}):
            with self.subTest(data=data):
                self.write(data)
                self.assertEqual(f.read_epic_manifest(self.root, EPIC),
                                 (f.absent_directive(), f.MANIFEST_INVALID))

    def test_unreadable_reads_as_no_directive(self):
        path = self.write(None, raw='{not json')
        self.assertEqual(f.read_epic_manifest(self.root, EPIC),
                         (f.absent_directive(), f.MANIFEST_UNREADABLE))
        path.write_text(json.dumps(['a list']))
        self.assertEqual(f.read_epic_manifest(self.root, EPIC)[1],
                         f.MANIFEST_UNREADABLE)
        path.write_text(' ' * (f.EPIC_MANIFEST_LIMIT + 1))
        self.assertEqual(f.read_epic_manifest(self.root, EPIC)[1],
                         f.MANIFEST_UNREADABLE)

    def test_a_link_is_not_followed(self):
        real = Path(self.root, 'real.json')
        real.write_text(json.dumps({'branch': 'epic/e-1',
                                    'merge_policy': 'manual'}))
        path = Path(self.root, '.ticket-auto', 'initiatives', EPIC, 'epic',
                    'manifest.json')
        path.parent.mkdir(parents=True)
        os.symlink(real, path)
        self.assertEqual(f.read_epic_manifest(self.root, EPIC),
                         (f.absent_directive(), f.MANIFEST_UNREADABLE))

    def test_bad_ids_and_roots_read_nothing(self):
        for root, epic in ((self.root, '../x'), (self.root, 'a.b'),
                           (self.root, ''), ('', EPIC), (None, EPIC)):
            with self.subTest(root=root, epic=epic):
                self.assertEqual(f.read_epic_manifest(root, epic),
                                 (f.absent_directive(), f.MANIFEST_MISSING))

    def test_the_6b_known_false_hold_under_another_name(self):
        # Decision 3.2 (#524): a manifest under another folder name reads
        # as no manifest, so a valid directive is looser and is held once.
        self.write({'branch': 'epic/e-1', 'merge_policy': 'manual'},
                   epic='INIT-9')
        record, status = f.read_epic_manifest(self.root, EPIC)
        self.assertEqual(status, f.MANIFEST_MISSING)
        self.assertEqual(f.directive_change_kind(record, _rec()),
                         f.KIND_LOOSEN)


class Episodes(unittest.TestCase):
    """The rebuild of `pending`, `confirmed` and the episode (3.7, 3.9)."""

    def setUp(self):
        self.led = _Ledger()
        self.base = _rec(merge='manual')
        self.led.seen(self.base, compared=f.KIND_SAME)

    def loosen(self, record, previous=None):
        return self.led.seen(record, source=f.DIRECTIVE_CHANGED,
                             previous=previous or self.base['sha256'])

    def test_a_loosening_opens_an_episode_at_its_note(self):
        loose = _rec(merge='on-all-children-done')
        opened = self.loosen(loose)
        self.assertEqual(self.led.entry()['pending'],
                         {'record': loose, 'episode_seq': opened})
        # The facts keep the effective values while it is pending.
        self.assertEqual(self.led.values()['merge_policy'], 'manual')

    def test_the_same_pending_record_keeps_its_episode(self):
        loose = _rec(merge='on-all-children-done')
        opened = self.loosen(loose)
        self.led.note(f.TOPIC_DIRECTIVE_HOLD, {
            'epic': EPIC, 'episode': opened, 'to': loose['sha256'],
            'tickets': [TID], 'count': 1})
        self.assertEqual(self.led.entry()['pending']['episode_seq'], opened)
        self.assertEqual(self.led.entry()['held'], [opened])

    def test_another_looser_record_is_a_new_episode(self):
        first = self.loosen(_rec(merge='on-all-children-done'))
        second_rec = _rec(uat='epic')
        second = self.loosen(second_rec)
        self.assertNotEqual(first, second)
        self.assertEqual(self.led.entry()['pending'],
                         {'record': second_rec, 'episode_seq': second})

    def test_the_tracker_put_back_ends_the_episode(self):
        self.loosen(_rec(merge='on-all-children-done'))
        self.led.seen(self.base, source=f.DIRECTIVE_CHANGED,
                      previous=_rec(merge='on-all-children-done')['sha256'])
        self.assertIsNone(self.led.entry()['pending'])
        self.assertIsNone(self.led.index.directive_pending(EPIC))

    def test_a_confirm_makes_the_record_effective_and_confirmed(self):
        loose = _rec(merge='on-all-children-done', uat='epic')
        opened = self.loosen(loose)
        self.led.effective(loose, f.HOW_CONFIRMED, episode=opened,
                           decision_seq=opened + 1,
                           previous=self.base['sha256'])
        entry = self.led.entry()
        self.assertIsNone(entry['pending'])
        self.assertTrue(entry['confirmed'])
        got = self.led.values()
        self.assertEqual(got['state'], f.DIRECTIVE_VERIFIED)
        self.assertEqual(got['uat_policy'], 'epic')
        self.assertTrue(got['confirmed'])
        facts = self.led.index.ticket(TID)
        text = f.render(facts, directive=got)
        self.assertIn('CONTROL_DIRECTIVE_CONFIRMED=1\n', text)
        self.assertIn('CONTROL_UAT_POLICY=epic\n', text)
        # A later loosening is a new episode; the confirm stays until a
        # tightening or another confirm replaces the effective record.
        again = self.loosen(_rec(branch='epic/other'), loose['sha256'])
        self.assertEqual(self.led.entry()['pending']['episode_seq'], again)
        self.assertTrue(self.led.values()['confirmed'])
        self.led.effective(_rec(merge='manual', uat='per-ticket',
                                branch='epic/other'), f.HOW_TIGHTENED)
        self.assertFalse(self.led.values()['confirmed'])

    def test_one_shared_rule_for_the_index_and_a_plain_dict(self):
        # The confirm command (6b-C) applies the same notes to a dict.
        entries = {}
        loose = _rec(uat='epic')
        f.directive_apply(entries, f.TOPIC_DIRECTIVE,
                          _seen(self.base, compared=f.KIND_SAME), 1)
        f.directive_apply(entries, f.TOPIC_DIRECTIVE,
                          _seen(loose, source=f.DIRECTIVE_CHANGED,
                                previous=self.base['sha256']), 5)
        self.assertEqual(entries[EPIC]['pending'],
                         {'record': loose, 'episode_seq': 5})
        self.assertEqual(f.directive_apply(entries, 'other', {}, 6),
                         'ignored')

    def test_a_6a_recorder_entry_is_filled(self):
        # Slice 6a's recorder makes `{'first', 'latest'}` entries in memory.
        self.led.index.directives['E-2'] = {'first': _rec(),
                                            'latest': _rec()}
        self.assertEqual(self.led.values(epic='E-2')['state'],
                         f.DIRECTIVE_UNVERIFIED)
        self.assertIsNone(self.led.index.directive_pending('E-2'))


class Notes(unittest.TestCase):
    """The new topics, each with an ext check (P13)."""

    def test_the_topics_are_note_topics_with_checks(self):
        for topic in (f.TOPIC_DIRECTIVE_EFFECTIVE, f.TOPIC_DIRECTIVE_HOLD,
                      f.TOPIC_DIRECTIVE_MALFORMED, f.TOPIC_DIRECTIVE_PARENT):
            with self.subTest(topic=topic):
                self.assertIn(topic, f.NOTE_TOPICS)
                self.assertIn(topic, f.NOTE_CHECKS)

    def test_compared_on_epic_directive(self):
        self.assertTrue(f.directive_ext_ok(_seen(_rec())))
        for kind in f.DIRECTIVE_KINDS:
            self.assertTrue(f.directive_ext_ok(_seen(_rec(), compared=kind)))
        self.assertFalse(f.directive_ext_ok(_seen(_rec(), compared='x')))
        self.assertFalse(f.directive_ext_ok(_seen(
            _rec(), source=f.DIRECTIVE_CHANGED, previous='a' * 64,
            compared=f.KIND_SAME)))

    def test_directive_effective(self):
        ok = f.directive_effective_ext_ok
        self.assertTrue(ok(_effective(_rec(), f.HOW_MANIFEST)))
        self.assertTrue(ok(_effective(_rec(False), f.HOW_TIGHTENED,
                                      previous='b' * 64, ticket=TID,
                                      generation=None)))
        self.assertTrue(ok(_effective(_rec(), f.HOW_CONFIRMED, episode=3,
                                      decision_seq=9)))
        bad = [
            _effective(_rec(), 'guessed'),
            _effective(_rec(), f.HOW_CONFIRMED),
            _effective(_rec(), f.HOW_CONFIRMED, episode=3),
            _effective(_rec(), f.HOW_MANIFEST, episode=3, decision_seq=9),
            _effective(_rec(), f.HOW_CONFIRMED, episode=-1, decision_seq=9),
            dict(_effective(_rec(), f.HOW_MANIFEST), sha256='c' * 64),
            _effective(_rec(), f.HOW_MANIFEST, previous='nothex'),
            _effective(_rec(), f.HOW_MANIFEST, ticket='../x'),
            dict(_effective(_rec(), f.HOW_MANIFEST), extra_key=1),
            dict(_effective(_rec(), f.HOW_MANIFEST), epic='../e'),
        ]
        for ext in bad:
            with self.subTest(ext=ext):
                self.assertFalse(ok(ext))

    def test_directive_hold(self):
        ok = f.directive_hold_ext_ok
        good = {'epic': EPIC, 'episode': 4, 'to': 'a' * 64,
                'tickets': [TID, 'WIL-8'], 'count': 2}
        self.assertTrue(ok(good))
        self.assertTrue(ok(dict(good, tickets=[f'WIL-{n}' for n in range(50)],
                                count=70)))
        for change in ({'tickets': [f'WIL-{n}' for n in range(51)],
                        'count': 51},
                       {'count': 1}, {'tickets': [TID, TID]},
                       {'to': 'x'}, {'episode': None},
                       {'tickets': ['bad id']}, {'ticket': TID}):
            with self.subTest(change=change):
                self.assertFalse(ok(dict(good, **change)))

    def test_directive_malformed(self):
        ok = f.directive_malformed_ext_ok
        good = {'epic': EPIC, 'ticket': TID, 'fetch_hash': '', 'generation':
                None}
        self.assertTrue(ok(good))
        self.assertTrue(ok(dict(good, fetch_hash='d' * 64, generation=3)))
        for change in ({'fetch_hash': 'x'}, {'generation': -1},
                       {'epic': ''}, {'text': 'Merge Policy: yolo'}):
            with self.subTest(change=change):
                self.assertFalse(ok(dict(good, **change)))

    def test_directive_parent_changed(self):
        ok = f.directive_parent_ext_ok
        good = {'ticket': TID, 'from_epic': EPIC, 'to_epic': 'E-2',
                'generation': 2}
        self.assertTrue(ok(good))
        self.assertTrue(ok(dict(good, to_epic='')))      # a lost parent
        # Round R3 (R3-M1): back to the link's epic.
        self.assertTrue(ok(dict(good, to_epic=EPIC)))
        for change in ({'from_epic': ''},
                       {'to_epic': '../x'}):
            with self.subTest(change=change):
                self.assertFalse(ok(dict(good, **change)))

    def test_a_bad_note_is_skipped_and_counted(self):
        led = _Ledger()
        led.note(f.TOPIC_DIRECTIVE_EFFECTIVE, {'epic': EPIC})
        led.note(f.TOPIC_DIRECTIVE_PARENT, {'ticket': TID})
        self.assertEqual(led.index.skipped, 2)
        self.assertEqual(led.index.directives, {})

    def test_the_rebuild_remembers_moves_and_malformed_versions(self):
        led = _Ledger()
        led.seen(_rec(), compared=f.KIND_SAME)
        led.note(f.TOPIC_DIRECTIVE_PARENT, {
            'ticket': TID, 'from_epic': EPIC, 'to_epic': '',
            'generation': 1})
        led.note(f.TOPIC_DIRECTIVE_MALFORMED, {
            'epic': EPIC, 'ticket': TID, 'fetch_hash': 'e' * 64,
            'generation': 1})
        self.assertIn((TID, EPIC, ''), led.index.directive_moves)
        self.assertEqual(led.entry()['malformed'], 'e' * 64)
        # A malformed directive changes nothing else (decision 3.3).
        self.assertEqual(led.values()['state'], f.DIRECTIVE_VERIFIED)
        self.assertIsNone(led.entry()['pending'])


class FactsFile(unittest.TestCase):

    def test_the_confirmed_name_is_in_the_file(self):
        self.assertIn('CONTROL_DIRECTIVE_CONFIRMED', f.FILE_NAMES)
        text = f.render()
        self.assertIn('CONTROL_DIRECTIVE_CONFIRMED=0\n', text)
        self.assertIn('CONTROL_DIRECTIVE_STATE=none\n', text)

    def test_no_link_and_a_failed_first_fetch(self):
        index = f.FactsIndex()
        facts = index.ticket(TID)
        self.assertEqual(index.directive_values(facts)['state'],
                         f.DIRECTIVE_NONE)
        facts.directive_failed = True
        self.assertEqual(index.directive_values(facts)['state'],
                         f.DIRECTIVE_UNVERIFIED)
        self.assertEqual(index.directive_values(None)['state'],
                         f.DIRECTIVE_NONE)

    def test_an_absent_effective_record_is_verified_with_defaults(self):
        led = _Ledger()
        led.seen(_rec(False), compared=f.KIND_SAME)
        self.assertEqual(led.values(), {
            'state': f.DIRECTIVE_VERIFIED, 'merge_policy': '',
            'uat_policy': 'per-ticket', 'integration': '',
            'confirmed': False, 'epic': EPIC})

    def test_a_link_to_an_epic_not_in_memory_is_unverified(self):
        # Decision 3.12: an epic dropped or past the limit runs with
        # today's values.
        self.assertEqual(_Ledger().values(epic='E-404')['state'],
                         f.DIRECTIVE_UNVERIFIED)


class Limit(unittest.TestCase):
    """Decision 3.12."""

    def test_idle_epics_are_pruned_at_the_limit(self):
        led = _Ledger()
        with mock.patch.object(f, 'DIRECTIVE_EPICS_LIMIT', 4):
            for n in range(4):
                led.seen(_rec(), epic=f'E-{n}', compared=f.KIND_SAME)
            # E-1 pending, E-2 linked to an active ticket.
            led.seen(_rec(uat='epic'), epic='E-1',
                     source=f.DIRECTIVE_CHANGED,
                     previous=_rec()['sha256'])
            gone = led.index.prune_directives(
                keep={'E-2'}, last_check={'E-0': 50.0, 'E-3': 10.0},
                limit=4)
            self.assertEqual(gone, 1)
            self.assertEqual(sorted(led.index.directives),
                             ['E-0', 'E-1', 'E-2'])
            self.assertEqual(led.index.directive_pruned, 1)
            # Nothing to do with room left.
            self.assertEqual(led.index.prune_directives(limit=4), 0)
            # More room than idle epics: only the idle go.
            self.assertEqual(led.index.prune_directives(
                keep={'E-2'}, room=5, limit=4), 1)
            self.assertEqual(sorted(led.index.directives), ['E-1', 'E-2'])

    def test_the_rebuild_drops_the_oldest_idle_epic_at_the_limit(self):
        led = _Ledger()
        with mock.patch.object(f, 'DIRECTIVE_EPICS_LIMIT', 2):
            led.seen(_rec(), epic='E-0', compared=f.KIND_SAME)
            led.seen(_rec(), epic='E-1', compared=f.KIND_SAME)
            led.seen(_rec(uat='epic'), epic='E-0',
                     source=f.DIRECTIVE_CHANGED, previous=_rec()['sha256'])
            led.seen(_rec(), epic='E-2', compared=f.KIND_SAME)
            # E-0 is pending, so the idle E-1 went.
            self.assertEqual(sorted(led.index.directives), ['E-0', 'E-2'])
            led.seen(_rec(uat='epic'), epic='E-2',
                     source=f.DIRECTIVE_CHANGED, previous=_rec()['sha256'])
            led.seen(_rec(), epic='E-3', compared=f.KIND_SAME)
            # Both pending: nothing dropped, the new epic counted.
            self.assertEqual(sorted(led.index.directives), ['E-0', 'E-2'])
            self.assertEqual(led.index.directive_over, 1)


if __name__ == '__main__':
    unittest.main()


# ════════════════════════════════════════════════════════════════════════
# Slice 6b-B1: detection, the request, the level-triggered hold and the
# dispatch wait (plan-6b 6b-B1, decisions 3.1 to 3.10, addenda 1 and 2).
# A real Recorder over a scratch ledger (`test_facts_directive._DirEnv`)
# and the supervisor's two 6b-B1 methods bound to a small object with a
# real ControlHolds; one end-to-end case through `FactsHarness`.
# ════════════════════════════════════════════════════════════════════════

import threading  # noqa: E402
import types  # noqa: E402

from fleetd import control_hold as hm  # noqa: E402
from fleetd import ledger as lg  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402
from fleetd.tests.test_facts import TID as RTID  # noqa: E402
from fleetd.tests.test_facts_directive import (  # noqa: E402
    OTHER, _DirEnv, _Tracker, _out)
from fleetd.tests.test_facts_supervisor import FactsHarness, _run  # noqa: E402

THIRD = 'TST-9'


def _got(state='ok', **kw):
    """A parsed fetch answer (`directive-fetch.sh` output read as data)."""
    return f.parse_directive(_out(state, **kw))


def _malformed(block='a' * 64):
    return f.parse_directive(_out('malformed') + f'DIRECTIVE_BLOCK_SHA256='
                             f'{block}\n')


def _manifest(env, branch='epic/e-1', merge='manual', uat='per-ticket',
              epic=EPIC):
    path = env.repos / '.ticket-auto' / 'initiatives' / epic / 'epic'
    path.mkdir(parents=True, exist_ok=True)
    (path / 'manifest.json').write_text(json.dumps(
        {'branch': branch, 'merge_policy': merge, 'uat_policy': uat}))


class _B1(unittest.TestCase):
    """A recorder (no fetch on its own: every answer is the tracker stub's)
    and the supervisor's 6b-B1 step on a small object."""

    def setUp(self):
        self.env = _DirEnv(self, _Tracker())
        self.rec = self.env.recorder()
        self.state_dir = self.env.root / 'state'
        self.state_dir.mkdir()
        self.sup = _Sup(self.rec, self.state_dir, self.env.clock)
        self.notify_ok = True

    def answer(self, tid, *answers):
        self.env.tracker.answers[tid] = list(answers)

    def dispatch(self, tid=RTID, gen=1):
        self.rec.first_dispatch(tid, gen, self.env.obs([], whole=True))
        self.rec.drain_once()

    def reap(self, tid=RTID, gen=2, wait=301):
        self.env.clock.now += wait
        self.rec.reaped(tid, 'STEP_1', gen, self.env.obs([], step='STEP_1'))
        self.rec.drain_once()

    def notices(self):
        """The notices the main loop's pass sends (`control_facts_notices`,
        notifier answering `self.notify_ok`), then the told notes drained."""
        sent = []

        def notify(thread, text):
            sent.append((thread, text))
            return self.notify_ok

        with mock.patch.object(self.sup, '_notify_control', notify):
            self.sup.control_facts_notices()
        self.sup._facts.drain_once()
        return sent

    def records(self, kind):
        return [r for r in self.env.records() if r['kind'] == kind]

    def held(self, tid=RTID):
        return (self.sup._control_holds.is_held(tid)
                and self.sup._control_holds.pause_code(tid)
                == hm.DIRECTIVE_CHANGED)

    def step(self):
        self.sup._control_hold_directive_step()
        self.rec.drain_once()


class _Sup:
    """`Supervisor._control_hold_directive_step` and
    `_directive_dispatch_wait_locked` on the parts they use."""

    _control_hold_directive_step = (
        sup_mod.Supervisor._control_hold_directive_step)
    _directive_dispatch_wait_locked = (
        sup_mod.Supervisor._directive_dispatch_wait_locked)
    _control_hold_say_once_locked = (
        sup_mod.Supervisor._control_hold_say_once_locked)
    _directive_paused_ended = sup_mod.Supervisor._directive_paused_ended
    _record_repos_root = sup_mod.Supervisor._record_repos_root
    control_facts_notices = sup_mod.Supervisor.control_facts_notices

    def _notify_control(self, thread, text):
        return True

    def __init__(self, rec, state_dir, clock):
        self._facts = rec
        self._control_hold_mod = hm
        self._state_dir = state_dir
        self._control_holds = hm.ControlHolds(str(state_dir), now=clock,
                                              path=state_dir / 'holds.json')
        self._facts_bracket_lock = threading.Lock()
        self._state_lock = threading.RLock()
        self._control_hold_told = set()
        self._control_hold_redrive = {}
        self._facts_notice_retry = []

    def queue(self, *tids):
        qfile = (self._state_dir
                 / f'fleet-{sup_mod.FLEET_INSTANCE_ID}-spawn-queue.jsonl')
        qfile.write_text(''.join(json.dumps({'tid': t, 'reason': 'x'}) + '\n'
                                 for t in tids))


class RecordFirstSight(_B1):
    """Decision 3.2: the first good fetch is compared with the epic
    manifest, read on the control side."""

    def test_equal_or_stricter_than_the_manifest_is_verified(self):
        _manifest(self.env, merge='on-all-children-done')
        self.answer(RTID, _got(merge='manual'))
        self.dispatch()
        (note,) = self.env.directive_notes()
        self.assertEqual(note['compared'], f.KIND_TIGHTEN)
        got = self.env.facts_file()
        self.assertEqual(got['CONTROL_DIRECTIVE_STATE'], f.DIRECTIVE_VERIFIED)
        self.assertEqual(got['CONTROL_MERGE_POLICY'], 'manual')
        self.assertEqual(got['CONTROL_INTEGRATION_BRANCH'], 'epic/e-1')
        self.assertEqual(got['CONTROL_DIRECTIVE_CONFIRMED'], '0')
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.assertEqual(self.env.notes_of(f.TOPIC_DIRECTIVE_EFFECTIVE), [])
        self.assertEqual(self.records('request'), [])

    def test_looser_than_the_manifest_holds(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(merge='on-all-children-done', uat='epic'))
        self.dispatch()
        (seen,) = self.env.directive_notes()
        self.assertEqual(seen['compared'], f.KIND_LOOSEN)
        (eff,) = self.env.notes_of(f.TOPIC_DIRECTIVE_EFFECTIVE)
        self.assertEqual(eff['how'], f.HOW_MANIFEST)
        self.assertEqual(eff['fields']['merge_policy'], 'manual')
        # The manifest's values decide; never looser than the flag off.
        got = self.env.facts_file()
        self.assertEqual(got['CONTROL_DIRECTIVE_STATE'], f.DIRECTIVE_VERIFIED)
        self.assertEqual(got['CONTROL_MERGE_POLICY'], 'manual')
        self.assertEqual(got['CONTROL_UAT_POLICY'], 'per-ticket')
        # The episode is the first sight's seq; one request for it.
        seq = next(r['seq'] for r in self.env.records()
                   if r.get('topic') == f.TOPIC_DIRECTIVE)
        self.assertEqual(self.rec.directive_pending_of(EPIC),
                         (seq, seen['sha256']))
        (request,) = self.records('request')
        self.assertEqual(request['ticket'], EPIC)
        self.assertEqual(request['type'], 'directive-change')
        self.assertEqual(request['content'], {
            'epic': EPIC, 'directive_sha256': seen['sha256']})
        self.assertEqual(request['options'], ['confirm', 'reject'])

    def test_no_manifest_reads_as_no_directive(self):
        self.answer(RTID, _got('absent'))
        self.dispatch()
        (note,) = self.env.directive_notes()
        self.assertEqual(note['compared'], f.KIND_SAME)
        self.assertEqual(self.env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)
        # A directive with no manifest (another folder name, #524) is the
        # known honest false hold: looser than "no directive".
        self.answer(OTHER, _got(epic='E-2'))
        self.dispatch(OTHER)
        self.assertIsNotNone(self.rec.directive_pending_of('E-2'))

    def test_a_6a_first_sight_is_compared_at_the_next_good_fetch(self):
        # Addendum 1: a 6a-era note (no `compared`) looser than the manifest
        # never becomes `verified` without a hold.
        _manifest(self.env, merge='manual')
        self.rec.drain_once()
        rec = self.rec
        rec.ledger.append('note', {'topic': f.TOPIC_DIRECTIVE}, {
            'epic': EPIC, 'ticket': RTID, 'generation': 1, 'present': False,
            'fields': {'branch': '', 'merge_policy': '',
                       'uat_policy': 'per-ticket'},
            'extra': {}, 'sha256': f.absent_directive()['sha256'],
            'source': f.DIRECTIVE_FIRST})
        rec.stop()
        again = self.env.recorder()
        again.drain_once()
        self.assertIsNone(again.directive_of(EPIC)['effective'])
        self.answer(RTID, _got('absent'))
        again.first_dispatch(RTID, 1, self.env.obs([], whole=True))
        again.drain_once()
        notes = self.env.directive_notes()
        self.assertEqual(notes[-1].get('compared'), f.KIND_LOOSEN)
        self.assertEqual(again.directive_of(EPIC)['effective']['fields'][
            'merge_policy'], 'manual')
        self.assertIsNotNone(again.directive_pending_of(EPIC))


class RecordChange(_B1):
    """Decision 3.1 on a later fetch, against the effective record."""

    def setUp(self):
        super().setUp()
        _manifest(self.env, merge='on-all-children-done')

    def test_tightening_takes_the_new_value_and_holds_nothing(self):
        self.answer(RTID, _got(merge='on-all-children-done'),
                    _got(merge='manual'))
        self.answer(OTHER, _got(merge='on-all-children-done'))
        self.dispatch()
        self.dispatch(OTHER)
        self.notices()
        self.reap()
        eff = self.env.notes_of(f.TOPIC_DIRECTIVE_EFFECTIVE)
        self.assertEqual([e['how'] for e in eff], [f.HOW_TIGHTENED])
        self.assertEqual(eff[0]['previous'], f.directive_hash(True, {
            'branch': 'epic/e-1', 'merge_policy': 'on-all-children-done',
            'uat_policy': 'per-ticket'}))
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        # Every active child of the epic gets the new value at once.
        for tid in (RTID, OTHER):
            self.assertEqual(self.env.facts_file_of(tid)[
                'CONTROL_MERGE_POLICY'], 'manual')
        (notice,) = self.notices()
        self.assertIn('stricter', notice[1])
        self.assertEqual(notice[0], EPIC)
        self.assertEqual(self.records('request'), [])

    def test_a_loosening_opens_an_episode_and_one_request_each(self):
        self.answer(RTID, _got(merge='on-all-children-done'),
                    _got(merge='on-all-children-done', uat='epic'),
                    _got(merge='on-all-children-done', branch='epic/other'))
        self.dispatch()
        self.reap()
        first = self.rec.directive_pending_of(EPIC)
        self.assertIsNotNone(first)
        self.reap(gen=3)
        second = self.rec.directive_pending_of(EPIC)
        self.assertNotEqual(first, second)
        self.assertGreater(second[0], first[0])
        requests = self.records('request')
        self.assertEqual(len(requests), 2)
        # The new episode's request supersedes the open one (3.9).
        self.assertEqual(requests[1]['supersedes'], requests[0]['request'])
        self.assertEqual(requests[1]['content']['directive_sha256'],
                         second[1])
        # The values in force do not move while it waits.
        self.assertEqual(self.env.facts_file()['CONTROL_MERGE_POLICY'],
                         'on-all-children-done')
        self.assertEqual(self.env.facts_file()['CONTROL_UAT_POLICY'],
                         'per-ticket')

    def test_a_request_is_not_appended_after_a_put_back(self):
        self.answer(RTID, _got(merge='on-all-children-done'))
        self.dispatch()
        self.rec.ledger.fault = 'TEST'     # the next appends wait
        self.rec.state = 'fault'
        self.answer(RTID, _got(uat='epic', merge='on-all-children-done'),
                    _got(merge='on-all-children-done'))
        self.reap()
        self.assertIsNotNone(self.rec.directive_pending_of(EPIC))
        self.reap(gen=3)
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.rec.ledger.fault = None
        self.rec.state = 'ok'
        self.rec.drain_once()
        self.assertEqual(self.records('request'), [])
        self.assertEqual(len(self.env.directive_notes()), 3)


class Hold(_B1):

    def test_t66_a_loosening_holds_running_and_queued_children(self):
        # One child dispatched (its worker runs), one active and idle
        # between steps, one queued and never fetched: all are held.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.answer(OTHER, _got())
        # Every child sees the same epic: the queued one's fetch comes
        # after the change.
        self.answer(THIRD, _got(merge='on-all-children-done'))
        self.dispatch()
        self.dispatch(OTHER)
        self.sup.queue(THIRD)
        self.step()
        self.assertFalse(any(self.held(t) for t in (RTID, OTHER, THIRD)))
        self.reap()                       # the epic loosens
        self.step()
        self.assertTrue(self.held(RTID))
        self.assertTrue(self.held(OTHER))
        # The queued child waits one fetch, then is held (P1).
        self.assertTrue(self.sup._directive_dispatch_wait_locked(THIRD))
        self.assertFalse(self.held(THIRD))
        self.rec.drain_once()
        self.assertTrue(self.sup._directive_dispatch_wait_locked(THIRD))
        self.assertTrue(self.held(THIRD))
        self.step()
        self.assertTrue(all(self.held(t) for t in (RTID, OTHER, THIRD)))
        # One `directive-hold` note per epic and episode, not per child.
        notes = self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD)
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['episode'],
                         self.rec.directive_pending_of(EPIC)[0])
        self.assertEqual(notes[0]['tickets'], sorted([RTID, OTHER]))
        self.step()
        self.assertEqual(len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD)), 1)
        # A person pause has no timer.
        self.assertIsNone(self.sup._control_holds.pause_end(RTID))

    def test_f6_a_failed_first_fetch_holds_and_waits_for_nothing(self):
        self.answer(RTID, None)
        self.answer(THIRD, None)
        self.dispatch()
        self.sup.queue(THIRD)
        self.step()
        self.assertFalse(self.held(RTID))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(THIRD))
        self.rec.drain_once()
        self.assertFalse(self.sup._directive_dispatch_wait_locked(THIRD))
        self.assertFalse(self.held(THIRD))

    def test_the_episode_is_the_seq_of_the_opening_note(self):
        # Until the note is appended the hold's episode is `unrecorded`
        # (a faulted ledger holds anyway, P5); the key then moves to the
        # seq, and the ticket stays held throughout.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.rec.ledger.fault = 'TEST'
        self.rec.state = 'fault'
        self.reap()
        self.assertEqual(self.rec.directive_pending_of(EPIC)[0],
                         f.DIRECTIVE_EPISODE_UNRECORDED)
        self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD), [])
        self.rec.ledger.fault = None
        self.rec.state = 'ok'
        self.rec.drain_once()
        seq = self.rec.directive_pending_of(EPIC)[0]
        self.assertIsInstance(seq, int)
        changed = [r for r in self.env.records()
                   if r.get('topic') == f.TOPIC_DIRECTIVE
                   and r['ext']['source'] == f.DIRECTIVE_CHANGED]
        self.assertEqual(changed[0]['seq'], seq)
        self.step()
        self.assertTrue(self.held())
        (note,) = self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD)
        self.assertEqual(note['episode'], seq)
        # The start notice went out once, at the first hold.
        texts = [t for _e, t in self.notices()]
        self.assertEqual(len([t for t in texts
                              if t.startswith('DIRECTIVE_CHANGED')]), 1)


class Level(_B1):
    """P17: the hold is level-triggered."""

    def _pending(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.assertTrue(self.held())

    def test_a_lost_hold_file_entry_is_recreated(self):
        self._pending()
        path = self.state_dir / 'holds.json'
        path.unlink()
        self.sup._control_holds = hm.ControlHolds(
            str(self.state_dir), now=self.env.clock, path=path)
        self.assertFalse(self.held())
        self.step()
        self.assertTrue(self.held())

    def test_a_child_linked_later_is_held(self):
        self._pending()
        self.answer(OTHER, _got(merge='on-all-children-done'))
        self.dispatch(OTHER)
        self.assertFalse(self.held(OTHER))
        self.step()
        self.assertTrue(self.held(OTHER))

    def test_a_ticket_with_a_put_off_job_stays_held_after_a_restart(self):
        # After a restart a ticket whose reap the hold put off has no worker
        # and no queue entry, so it is not active: its recorded link keeps
        # it in scope while the epic still waits for a person.
        self._pending()
        self.rec.stop()
        rec = self.env.recorder()
        rec.drain_once()
        self.sup._facts = self.rec = rec
        self.sup._control_hold_redrive = {RTID: ('replay', 2, 0, 'exit')}
        self.step()
        self.assertTrue(self.held())
        # Review of 6b-B1 (B1-M2): out of scope alone no longer ends the
        # pause while the epic it is for still waits. Review of 6b-B2
        # (SEC-3): a done run neither, while that epic waits; the put-back
        # (seen by the hold's own fetch) does.
        self.sup._control_hold_redrive = {}
        self.step()
        self.assertTrue(self.held())
        rec.terminal(RTID, 2, 'done')
        rec.drain_once()
        self.step()
        self.assertTrue(self.held())
        self.env.tracker.answers[RTID] = _got()
        self.env.clock.now += rec._directive_secs + 1
        self.step()
        self.step()
        self.assertIsNone(rec.directive_pending_of(EPIC))
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_a_held_child_stays_held_after_a_restart(self):
        self._pending()
        self.rec.stop()
        rec = self.env.recorder()
        rec.start_tickets([(RTID, 2, self.env.obs([]), 'STEP_2')])
        self.env.tracker.answers[RTID] = [_got(merge='on-all-children-done')]
        rec.drain_once()
        self.sup._facts = self.rec = rec
        self.sup._control_holds = hm.ControlHolds(
            str(self.state_dir), now=self.env.clock,
            path=self.state_dir / 'other-holds.json')
        self.step()
        self.assertTrue(self.held())


class Release(_B1):

    def setUp(self):
        super().setUp()
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.assertTrue(self.held())
        self.notices()

    def test_the_tracker_put_back_releases_with_no_person(self):
        self.answer(RTID, _got())
        self.reap(gen=3)
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        (notice,) = self.notices()
        self.assertIn('back to the values', notice[1])
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        # Held again by a later loosening: a new episode.
        self.answer(RTID, _got(merge='on-all-children-done'))
        self.reap(gen=4)
        self.step()
        self.assertTrue(self.held())

    def test_a_tightening_releases_too(self):
        self.answer(RTID, _got(merge='manual', uat='per-ticket',
                               branch='epic/e-1'))
        self.reap(gen=3)
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_a_done_child_is_released_once_its_epic_settles(self):
        # Review of 6b-B2 (SEC-3): a done run alone never ends the pause
        # while the epic it is for waits.
        self.rec.terminal(RTID, 2, 'done')
        self.rec.drain_once()
        self.rec.forget(RTID)
        self.rec.drain_once()
        self.step()
        self.assertTrue(self.held())
        self.env.tracker.answers[RTID] = _got()
        self.env.clock.now += self.rec._directive_secs + 1
        self.step()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_a_faulted_ledger_holds_and_releases_nothing(self):
        self.rec.ledger.fault = 'TEST'
        self.rec.state = 'fault'
        self.answer(RTID, _got())
        self.reap(gen=3)
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.step()
        self.assertTrue(self.held())
        self.rec.ledger.fault = None
        self.rec.state = 'ok'
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_a_timed_pause_during_the_hold_does_not_release_it(self):
        with self.sup._facts_bracket_lock:
            self.sup._control_holds.record(
                RTID, hm.MODE_LOOSENED, hm.evidence_mode('auto'))
        self.env.clock.now += 10 * 3600
        self.sup._control_holds.run_pass()
        self.step()
        self.assertTrue(self.held())


class Dispatch(_B1):

    def test_a_new_ticket_waits_one_fetch(self):
        self.answer(RTID, _got('absent'))
        self.sup.queue(RTID)
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        # Asked again before the fetch: no second fetch is planned.
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertEqual(self.env.tracker.calls, [RTID])
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))
        self.assertEqual(self.env.tracker.calls, [RTID])
        # The precheck links nothing (the dispatch's own fetch does).
        self.assertEqual(self.env.link_notes(), [])

    def test_a_failed_fetch_dispatches(self):
        for answer in (None, _got('no-parent'), _malformed()):
            with self.subTest(answer=answer):
                rec = self.env.recorder()
                self.sup._facts = rec
                self.env.tracker.answers[RTID] = [answer]
                self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
                rec.drain_once()
                self.assertFalse(
                    self.sup._directive_dispatch_wait_locked(RTID))

    def test_a_dropped_dispatch_fetch_is_put_back(self):
        # Review 6A-7: a fetch the pass's budget drops is planned again.
        self.answer(RTID, _got('absent'))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        with mock.patch.object(f, 'PR_PASS_BUDGET_SECS', 0.0):
            self.rec.drain_once()
        self.assertEqual(self.env.tracker.calls, [])
        self.assertEqual(self.rec.health()['directive_fetches_put_back'], 1)
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))

    def test_flag_off_waits_for_nothing(self):
        self.sup._facts = None
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))
        self.sup._facts = self.rec
        self.sup._control_holds = None
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))


class Malformed(_B1):

    def setUp(self):
        super().setUp()
        _manifest(self.env, merge='manual')

    def test_no_stop_no_hold_one_notice_per_version(self):
        self.answer(RTID, _got(), _malformed('a' * 64), _malformed('a' * 64),
                    _malformed('b' * 64))
        self.dispatch()
        before = self.env.facts_file()
        for gen in (2, 3, 4):
            self.reap(gen=gen)
        notes = self.env.notes_of(f.TOPIC_DIRECTIVE_MALFORMED)
        self.assertEqual([n['fetch_hash'] for n in notes],
                         ['a' * 64, 'b' * 64])
        self.assertEqual(len([n for n in self.notices()
                              if 'does not read' in n[1]]), 2)
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        keys = ('CONTROL_DIRECTIVE_STATE', 'CONTROL_MERGE_POLICY',
                'CONTROL_UAT_POLICY', 'CONTROL_INTEGRATION_BRANCH')
        self.assertEqual({k: self.env.facts_file()[k] for k in keys},
                         {k: before[k] for k in keys})
        self.assertEqual(self.rec.health()['directive_unreadable'], 1)

    def test_a_good_fetch_ends_the_spell(self):
        self.answer(RTID, _got(), _malformed(), _got(), _malformed())
        self.dispatch()
        for gen in (2, 3, 4):
            self.reap(gen=gen)
        self.assertEqual(len(self.env.notes_of(f.TOPIC_DIRECTIVE_MALFORMED)),
                         2)
        self.assertEqual(self.rec.health()['directive_unreadable'], 1)

    def test_a_malformed_first_sight_notes_nothing(self):
        self.answer(RTID, _malformed())
        self.dispatch()
        self.assertEqual(self.env.notes_of(f.TOPIC_DIRECTIVE_MALFORMED), [])
        self.assertEqual(self.env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_UNVERIFIED)


class Parent(_B1):

    def test_a_move_keeps_the_old_values_and_sends_one_notice(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(epic='E-9', merge='on-all-children-done'),
                    _got(epic='E-9', merge='on-all-children-done'),
                    _got('no-parent'))
        self.dispatch()
        before = self.env.facts_file()
        self.notices()
        self.reap()
        self.reap(gen=3)
        (note,) = self.env.notes_of(f.TOPIC_DIRECTIVE_PARENT)
        note.pop('intent')
        self.assertEqual(note, {'ticket': RTID, 'from_epic': EPIC,
                                'to_epic': 'E-9', 'generation': 2})
        (notice,) = self.notices()
        self.assertEqual(notice[0], RTID)
        self.assertIn('holds nothing', notice[1])
        self.assertIsNone(self.rec.directive_of('E-9'))
        self.assertEqual(self.env.facts_file()['CONTROL_MERGE_POLICY'],
                         before['CONTROL_MERGE_POLICY'])
        # A lost parent is a move to none: its own note.
        self.reap(gen=4)
        moves = self.env.notes_of(f.TOPIC_DIRECTIVE_PARENT)
        self.assertEqual([m['to_epic'] for m in moves], ['E-9', ''])
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_the_old_epics_check_time_is_not_stamped(self):
        # Review 6a round 2: a re-parent stamps the ticket's own key only.
        self.answer(RTID, _got(), _got(epic='E-9'))
        self.dispatch()
        self.reap()
        self.assertEqual(self.rec._directive_last[('epic', EPIC)],
                         self.env.clock.now - 301)
        self.assertEqual(self.rec._directive_last[('ticket', RTID)],
                         self.env.clock.now)

    def test_the_merge_time_forced_fetch_of_a_reparented_ticket(self):
        # Review 6a round 2: the merge's forced fetch of a re-parented
        # ticket records the move only; the link stands.
        self.answer(RTID, _got(), _got(epic='E-9'))
        self.dispatch()
        ctx = {'tid': RTID, 'control_facts': self.rec}
        orchestration.directive_before_merge(ctx, 30, force=True)
        self.rec.drain_once()
        self.assertEqual(self.rec.facts_of(RTID)['directive'], {'epic': EPIC})
        self.assertEqual(len(self.env.notes_of(f.TOPIC_DIRECTIVE_PARENT)), 1)
        self.assertIsNone(self.rec.directive_of('E-9'))

    def test_logged_once_per_epoch_across_a_stop(self):
        # Review 6A-8: the told set is pruned by epoch, not by activity.
        self.answer(RTID, _got(), _got(epic='E-9'), _got(epic='E-9'))
        self.dispatch()
        self.reap()
        self.rec.forget(RTID)
        self.rec.drain_once()
        self.rec.start_tickets([(RTID, 3, self.env.obs([]), 'STEP_2')])
        self.env.clock.now += 301
        self.rec.drain_once()
        self.assertEqual(len([ln for ln in self.env.lines
                              if 'keeps its epic' in ln]), 1)


class Notices(_B1):

    def test_one_notice_per_episode_and_capped_reminders(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.step()
        texts = [t for _e, t in self.notices()]
        self.assertEqual(len(texts), 1)
        self.assertTrue(texts[0].startswith('DIRECTIVE_CHANGED: epic E-1'))
        self.assertIn('fleet-directive-confirm.sh E-1', texts[0])
        self.assertIn(RTID, texts[0])
        sent = 0
        for _ in range(10):
            self.env.clock.now += f.DIRECTIVE_REMIND_SECS
            self.step()
            sent += len(self.notices())
        self.assertEqual(sent, f.DIRECTIVE_REMINDERS)

    def test_at_most_six_notices_per_epic_an_hour(self):
        _manifest(self.env, merge='manual')
        flips = [_got()] + [_got(merge='on-all-children-done'), _got()] * 6
        self.answer(RTID, *flips)
        self.dispatch()
        for gen in range(2, 2 + 12):
            # Within one hour: every boundary fetches (no interval).
            self.rec._directive_last.clear()
            self.rec.reaped(RTID, 'STEP_1', gen,
                            self.env.obs([], step='STEP_1'))
            self.rec.drain_once()
            self.step()
        self.assertLessEqual(len(self.notices()),
                             f.DIRECTIVE_NOTICES_PER_HOUR)
        self.assertGreater(self.rec.health()['directive_notices_over'], 0)


class FetchOrder(_B1):

    def test_fetches_run_before_the_reads(self):
        # Review 6A-7: a slow read must not crowd out a fetch.
        order = []
        self.rec._directive_read = lambda tid, t: (order.append('fetch'),
                                                   _got('absent'))[1]
        self.rec._do_reads = lambda tasks, deadline=None: (
            order.append('read'), [])[1]
        self.rec._read_tasks.append({'tid': RTID})
        self.rec.first_dispatch(RTID, 1, self.env.obs([], whole=True))
        self.rec.drain_once()
        self.assertEqual(order[:2], ['fetch', 'read'])

    def test_a_dropped_forced_fetch_is_put_back_with_force(self):
        self.answer(RTID, _got('absent'))
        with mock.patch.object(f, 'PR_PASS_BUDGET_SECS', 0.0):
            self.dispatch()
        self.assertEqual(self.env.tracker.calls, [])
        (task,) = self.rec._directive_tasks
        self.assertTrue(task['force'])
        self.rec.drain_once()
        self.assertEqual(self.env.tracker.calls, [RTID])
        self.assertEqual(self.env.link_notes()[0]['value'], {'epic': EPIC})


class RecorderLimit(_B1):

    def test_idle_epics_are_pruned_at_the_limit(self):
        self.answer(RTID, _got('absent', epic='E-2'))
        self.answer(OTHER, _got('absent', epic='E-3'))
        with mock.patch.object(f, 'DIRECTIVE_EPICS_LIMIT', 1):
            self.dispatch()
            self.rec.forget(RTID)
            self.rec.drain_once()
            self.dispatch(OTHER)
        self.assertIsNone(self.rec.directive_of('E-2'))
        self.assertIsNotNone(self.rec.directive_of('E-3'))
        self.assertEqual(self.rec.health()['directive_pruned'], 1)

    def test_nothing_to_drop_is_counted_and_told_once(self):
        self.answer(RTID, _got('absent', epic='E-2'))
        self.answer(OTHER, _got('absent', epic='E-3'))
        with mock.patch.object(f, 'DIRECTIVE_EPICS_LIMIT', 1):
            self.dispatch()
            self.dispatch(OTHER)
        self.assertIsNone(self.rec.directive_of('E-3'))
        self.assertEqual(self.env.facts_file_of(OTHER)[
            'CONTROL_DIRECTIVE_STATE'], f.DIRECTIVE_UNVERIFIED)
        self.assertEqual(self.rec.health()['directive_epics_over'], 1)
        self.assertEqual(len(self.notices()), 1)


# ── slice 6b-B2: the merge skip and health ─────────────────────────────────

_OID = 'e' * 40


class _GhCalls:
    def __init__(self):
        self.calls = []

    def __call__(self, args, timeout, env=None):
        self.calls.append(list(args))
        if args[:2] == ['pr', 'view'] and '--jq' in args:
            # merge-at-reviewed-commit: the head and base read right
            # before the merge (the commit `read` below answers).
            return f'{_OID} main'
        return ''


class Merge(_B1):
    """Plan-6b 6b-B2: fleetd's merge step skips with DIRECTIVE_CHANGED
    while the ticket's epic has a change episode; no pull request is read
    and no merge call is made."""

    def setUp(self):
        super().setUp()
        _manifest(self.env, merge='manual')
        self.log = self.env.root / 'merge.log'
        self.log.write_text('')

    def _inputs(self, tid):
        return orchestration.MergeInputs(
            tid=tid, log_file=str(self.log), requested='auto', mode='auto',
            merge_policy='', integration_branch='', complexity='simple',
            complex_allowed=False, outcome='Smooth', review_terminal='OK',
            route_verdict='', route_source='', pr_raw='12', ticket_branch='',
            repo='o/app', live=None, sources={})

    def merge(self, tid=RTID, retry=False, action=orchestration.MERGE_LIVE):
        gh = _GhCalls()
        ctx = {'tid': tid, 'control_facts': self.rec}
        if retry:
            ctx['merge_retry'] = True
        decision = orchestration.MergeDecision(action, '', 'x')
        with mock.patch.object(orchestration, 'gather_merge_inputs',
                               lambda c, lib_dir=None: self._inputs(tid)), \
                mock.patch.object(orchestration, 'decide_merge',
                                  lambda inputs: decision), \
                mock.patch.object(orchestration, 'read_pr_live',
                                  lambda *a, **k: {'oid': _OID,
                                                   'base': 'main'}), \
                mock.patch.object(orchestration, 'epic_checks',
                                  lambda *_a, **_kw: ('', '')), \
                mock.patch.object(orchestration, '_gh', gh):
            result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                                  ctx)
        return result, gh

    def _loosen(self):
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.assertIsNotNone(self.rec.directive_pending_of(EPIC))

    def test_merge_skips_with_directive_changed_while_pending(self):
        self._loosen()
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.SKIPPED)
        self.assertEqual(result.code, orchestration.DIRECTIVE_CHANGED)
        self.assertTrue(result.detail.startswith('DIRECTIVE_CHANGED: '))
        self.assertEqual(gh.calls, [])
        text = self.log.read_text()
        self.assertIn('|META|pr-auto-merge|skip|DIRECTIVE_CHANGED: epic '
                      f'{EPIC}\'s Branch Directive changed (episode '
                      f'{self.rec.directive_pending_of(EPIC)[0]})', text)
        # A retry of the deferred merge that still waits adds no line.
        result, gh = self.merge(retry=True)
        self.assertEqual(result.code, orchestration.DIRECTIVE_CHANGED)
        self.assertEqual(self.log.read_text(), text)
        self.assertEqual(gh.calls, [])

    def test_the_merge_goes_on_once_the_tracker_is_put_back(self):
        self._loosen()
        self.answer(RTID, _got())
        self.reap(gen=3)
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        result, gh = self.merge()
        self.assertEqual(result.status, orchestration.OK)
        self.assertEqual([c[:2] for c in gh.calls if '--jq' not in c],
                         [['pr', 'merge']])

    def test_a_merge_the_worker_made_is_still_observed(self):
        # Only fleetd's own merge call is skipped: a pull request merged
        # already is observed as before.
        self._loosen()
        result, gh = self.merge(action=orchestration.MERGE_OBSERVED)
        self.assertEqual(result.status, orchestration.OK)
        self.assertEqual(gh.calls, [])

    def test_a_never_fetched_running_child_is_compared_before_merge(self):
        # OTHER runs, but fleetd never fetched its directive in this
        # process: the merge step's fetch is its first sight, compared with
        # the manifest; a looser one opens an episode and the merge skips.
        read = self.rec._directive_read
        self.rec._directive_read = None
        self.dispatch(OTHER)
        self.rec._directive_read = read
        self.assertNotIn(OTHER, self.env.tracker.calls)
        self.answer(OTHER, _got(merge='on-all-children-done'))
        result, gh = self.merge(OTHER)
        self.assertEqual(self.env.tracker.calls.count(OTHER), 1)
        self.assertEqual(result.code, orchestration.DIRECTIVE_CHANGED)
        self.assertEqual(gh.calls, [])

    def test_a_retried_merge_after_the_run_is_judged_by_the_link(self):
        # The ticket is not active any more (a deferred merge retried after
        # its run): the recorded link still names the pending epic.
        self._loosen()
        self.rec.terminal(RTID, 2, 'done')
        self.rec.drain_once()
        self.rec.forget(RTID)
        self.rec.drain_once()
        self.assertEqual(self.rec.directive_merge_pending(RTID)[0], EPIC)
        result, gh = self.merge(retry=True)
        self.assertEqual(result.code, orchestration.DIRECTIVE_CHANGED)
        self.assertEqual(gh.calls, [])

    def _merge_after_live_read(self, ctx, during_read=None):
        """Unmanaged: the rule asks for the live read (`live`), and after
        it says `merge`. `during_read` runs while the pull request is read."""
        gh = _GhCalls()

        def decide(inputs):
            return orchestration.MergeDecision(
                orchestration.MERGE_LIVE if inputs.live is None
                else orchestration.MERGE, '', 'x')

        def read(*a, **k):
            if during_read is not None:
                during_read()
            return {'head': 'b', 'state': 'OPEN', 'oid': _OID, 'base': 'main'}
        with mock.patch.object(orchestration, 'gather_merge_inputs',
                               lambda c, lib_dir=None: self._inputs(RTID)), \
                mock.patch.object(orchestration, 'decide_merge', decide), \
                mock.patch.object(orchestration, 'read_pr_live', read), \
                mock.patch.object(orchestration, 'epic_checks',
                                  lambda *_a, **_kw: ('', '')), \
                mock.patch.object(orchestration, '_gh', gh):
            result = orchestration.run_auto_merge({'kind': 'auto_merge'},
                                                  ctx)
        return result, gh

    def test_a_change_seen_during_the_live_read_stops_the_merge(self):
        # The second look after the reads (dead since the action after the
        # live read became `merge`, never `live`): unmanaged, a directive
        # change that lands while the pull request is read stops the merge.
        result, gh = self._merge_after_live_read(
            {'tid': RTID, 'control_facts': self.rec}, self._loosen)
        self.assertEqual(result.code, orchestration.DIRECTIVE_CHANGED)
        self.assertEqual(gh.calls, [])

    def test_flag_off_the_second_look_changes_nothing(self):
        result, gh = self._merge_after_live_read({'tid': RTID})
        self.assertEqual(result.status, orchestration.OK)
        self.assertEqual([c[:2] for c in gh.calls if '--jq' not in c],
                         [['pr', 'merge']])

    def test_flag_off_or_an_old_recorder_skips_nothing(self):
        self.assertEqual(orchestration.directive_merge_skip({'tid': RTID}),
                         '')

        class _Old:
            def faulted_unread(self):
                return False
        self.assertEqual(orchestration.directive_merge_skip(
            {'tid': RTID, 'control_facts': _Old()}), '')

        class _Raises(_Old):
            def directive_merge_pending(self, tid):
                raise RuntimeError('x')
        self.assertEqual(orchestration.directive_merge_skip(
            {'tid': RTID, 'control_facts': _Raises()}), '')

    def test_before_the_first_read_nothing_is_pending(self):
        self._loosen()
        self.rec._loaded_once = False
        self.assertIsNone(self.rec.directive_merge_pending(RTID))


class Health(_B1):
    """`GET /health` `control_facts.directive` and the dashboard rows."""

    def test_pending_held_and_requests(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        got = self.rec.directive_health(held=1)
        (row,) = got['pending']
        self.assertEqual(row['epic'], EPIC)
        self.assertEqual(row['episode'],
                         self.rec.directive_pending_of(EPIC)[0])
        self.assertEqual(row['age_secs'], 0)
        self.assertEqual(got['held'], 1)
        self.assertEqual(got['requests'], 1)
        self.assertEqual(got['pending_total'], 1)
        self.env.clock.now += 7200
        self.assertEqual(self.rec.directive_health()['pending'][0][
            'age_secs'], 7200)
        self.assertEqual(self.rec.directive_epic_of(RTID), EPIC)
        self.assertEqual(self.rec.directive_epic_of('NOPE-1'), '')
        # A put-back: nothing pending.
        self.answer(RTID, _got())
        self.reap(gen=3)
        self.assertEqual(self.rec.directive_health()['pending'], [])

    def test_health_says_unreadable(self):
        _manifest(self.env)
        self.answer(RTID, _got(), _malformed())
        self.dispatch()
        self.reap()
        self.env.clock.now += 3 * 3600
        got = self.rec.directive_health()
        (row,) = got['malformed']
        self.assertEqual(row['epic'], EPIC)
        self.assertEqual(row['line'],
                         f'epic {EPIC}: directive unreadable for 3 hours')
        self.assertEqual(got['pending'], [])

    def test_at_most_twenty_epics_are_listed(self):
        for i in range(25):
            entry = f._directive_fill({})
            entry['pending'] = {'record': _rec(), 'episode_seq': i + 1}
            self.rec.index.directives[f'E-{i + 10}'] = entry
        got = self.rec.directive_health()
        self.assertEqual(len(got['pending']), f.DIRECTIVE_HEALTH_MAX)
        self.assertEqual(got['pending_total'], 25)

    def test_the_supervisor_block_and_the_status_rows(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        sup = self.sup
        sup._directive_health = types.MethodType(
            sup_mod.Supervisor._directive_health, sup)
        row_of = types.MethodType(
            sup_mod.Supervisor._control_hold_status_row, sup)
        holds = sup._control_holds.health()
        block = sup._directive_health(holds)
        self.assertEqual(block['held'], 1)
        (held,) = holds['held']
        self.assertEqual(row_of(held), {
            'tid': RTID, 'code': hm.DIRECTIVE_CHANGED,
            'remaining_secs': None, 'epic': EPIC})
        timed = {'tid': OTHER, 'code': hm.PR_UNKNOWN, 'remaining_secs': 5}
        self.assertEqual(row_of(timed), timed)

    def test_a_deferred_merge_ticket_is_in_scope_by_its_link(self):
        # After its run the ticket is not active; its deferred merge keeps
        # it in the level step's scope, so it stays held (and the deferral
        # does not age) until the change is settled.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.rec.terminal(RTID, 2, 'done')
        self.rec.drain_once()
        self.rec.forget(RTID)
        self.rec.drain_once()
        self.sup._merge_deferred = {RTID: {'first': 0}}
        self.step()
        self.assertTrue(self.held())
        # Out of scope, its run done: held while the epic waits (SEC-3),
        # released by the put-back.
        self.sup._merge_deferred = {}
        self.step()
        self.assertTrue(self.held())
        self.env.tracker.answers[RTID] = _got()
        self.env.clock.now += self.rec._directive_secs + 1
        self.step()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))


# ── review of 6b-B1 ────────────────────────────────────────────────────────

FOURTH = 'TST-11'


class ReviewB1(_B1):
    """The review of 6b-B1 (review-6b.md): every hold has an exit, and no
    release comes from a missing answer."""

    def always(self, tid, answer):
        # The tracker gives the same answer to every fetch (None: failed).
        self.env.tracker.answers[tid] = answer

    def interval(self):
        self.env.clock.now += self.rec._directive_secs + 1

    def _held(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.assertTrue(self.held())

    def restart(self):
        self.rec.stop()
        rec = self.env.recorder()
        self.sup._facts = self.rec = rec
        return rec

    # B1-M1: the hold's own fetch, with no boundary.

    def test_m1_an_active_held_ticket_sees_a_put_back(self):
        self._held()
        self.always(RTID, _got())
        calls = len(self.env.tracker.calls)
        self.step()
        self.step()
        self.assertEqual(len(self.env.tracker.calls), calls)   # not yet
        self.assertTrue(self.held())
        self.interval()
        self.step()
        self.step()
        self.assertEqual(len(self.env.tracker.calls), calls + 1)
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertEqual(self.rec.health()['directive_refetches'], 1)
        self.assertEqual(self.rec.directive_health()['refetches'], 1)

    def test_m1_a_waiting_held_ticket_sees_a_put_back(self):
        # After its run the ticket is held by a put-off job only.
        self._held()
        self.rec.forget(RTID)
        self.rec.drain_once()
        self.sup._control_hold_redrive = {RTID: ('replay', 2, 0, 'exit')}
        self.always(RTID, _got())
        self.interval()
        self.step()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_m1_a_re_parented_ticket_is_passed_over(self):
        # Two children of E-1; the one checked longest ago was moved to
        # another epic in the tracker: E-1 is fetched through the other
        # one at the next interval.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.answer(OTHER, _got(merge='on-all-children-done'))
        self.dispatch(OTHER)
        self.step()
        self.assertTrue(self.held(RTID) and self.held(OTHER))
        self.always(RTID, _got(epic='E-9'))
        self.always(OTHER, _got())
        self.rec._directive_last[('ticket', OTHER)] = self.env.clock.now + 1
        self.interval()
        self.step()
        self.step()
        self.assertEqual(self.env.tracker.calls[-1], RTID)
        self.assertTrue(self.held(RTID) and self.held(OTHER))
        self.interval()
        self.step()
        self.step()
        self.assertEqual(self.env.tracker.calls[-1], OTHER)
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        self.assertFalse(self.sup._control_holds.is_held(OTHER))

    def test_m1_known_limit_an_epic_no_ticket_names_stays_held(self):
        # Its only child names another parent: E-1 cannot be fetched, the
        # hold stays (a person's confirm, slice 6b-C, ends it); one fetch
        # per interval, not one per pass.
        self._held()
        self.always(RTID, _got(epic='E-9'))
        calls = len(self.env.tracker.calls)
        for _ in range(3):
            self.interval()
            self.step()
            self.step()
            self.step()
        self.assertEqual(len(self.env.tracker.calls), calls + 3)
        self.assertTrue(self.held())

    # B1-M2 / SEC-2: no release from a missing answer.

    def _queued_held(self):
        _manifest(self.env, merge='manual')
        self.sup.queue(RTID)
        self.answer(RTID, _got(merge='on-all-children-done'))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.step()
        self.assertTrue(self.held())

    def test_m2_a_failed_refetch_keeps_the_hold(self):
        # The reviewer's probe: the tracker is down at the re-fetch.
        self._queued_held()
        for answer in (None, _got('no-parent')):
            with self.subTest(answer=answer):
                self.always(RTID, answer)
                self.interval()
                for _ in range(3):
                    self.step()
                self.assertIsNotNone(self.rec.directive_pending_of(EPIC))
                self.assertTrue(self.held())
                self.assertEqual(
                    self.rec._directive_prechecked[RTID]['epic'], EPIC)

    def test_m2_a_tracker_re_parent_of_a_never_run_ticket_keeps_it(self):
        self._queued_held()
        self.always(RTID, _got('absent', epic='E-9'))
        for _ in range(2):
            self.interval()
            self.step()
            self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.rec._directive_prechecked[RTID]['epic'], EPIC)

    def test_m2_s4_restart_with_the_tracker_down_keeps_it(self):
        # A held queued ticket (never ran: no link) after a restart, with
        # no answer at all: its pause names its epic; it stays held.
        self._queued_held()
        self.assertEqual(self.sup._control_holds.pause_ref(RTID), EPIC)
        rec = self.restart()
        rec.drain_once()
        self.always(RTID, None)
        for _ in range(3):
            self.step()
            self.interval()
        self.assertTrue(self.held())
        # The tracker comes back, still loose: held; put back: released.
        self.always(RTID, _got(merge='on-all-children-done'))
        self.interval()
        self.step()
        self.step()
        self.assertTrue(self.held())
        self.always(RTID, _got())
        self.interval()
        self.step()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_s2_no_release_before_a_good_fetch_of_this_process(self):
        # The loosening's notes never reached the ledger (a fault, then a
        # restart): the rebuilt epic has no change, but the ticket is not
        # released before its epic is fetched again, and then it is held.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got())
        self.dispatch()
        self.rec.ledger.fault = 'TEST'
        self.rec.state = 'fault'
        self.answer(RTID, _got(merge='on-all-children-done'))
        self.reap()
        self.step()
        self.assertTrue(self.held())
        self.sup._control_hold_redrive = {RTID: ('replay', 2, 0, 'exit')}
        rec = self.restart()
        rec.drain_once()
        self.assertIsNone(rec.directive_pending_of(EPIC))
        self.always(RTID, None)
        self.step()
        self.step()
        self.assertTrue(self.held())
        self.always(RTID, _got(merge='on-all-children-done'))
        self.interval()
        self.step()
        self.step()
        self.assertIsNotNone(rec.directive_pending_of(EPIC))
        self.assertTrue(self.held())

    # B1-M3: nothing judged before the ledger's first read.

    def test_m3_a_replayed_manifest_note_never_replaces_the_effective(self):
        led = _Ledger()
        led.seen(_rec(merge='on-all-children-done'), compared=f.KIND_SAME)
        led.note(f.TOPIC_DIRECTIVE, _seen(_rec(merge='manual'),
                                         source=f.DIRECTIVE_CHANGED))
        led.effective(_rec(merge='manual'), f.HOW_TIGHTENED)
        led.effective(_rec(merge='on-all-children-done'), f.HOW_MANIFEST)
        self.assertEqual(led.entry()['effective']['fields']['merge_policy'],
                         'manual')

    def test_m3_no_fetch_before_the_first_read(self):
        # The reviewer's replay probe: the epic was tightened to `manual`
        # (its manifest says `on-all-children-done`); after a restart the
        # ledger cannot be read at first, and the tracker says a looser
        # value: nothing is fetched or judged until the read, then the fetch
        # is judged against `manual`.
        _manifest(self.env, merge='on-all-children-done')
        self.answer(RTID, _got(merge='on-all-children-done'),
                    _got(merge='manual'))
        self.dispatch()
        self.reap()
        rec = self.restart()
        self.always(RTID, _got(merge='on-all-children-done', uat='epic'))

        def faulted():
            rec.state = 'fault'
        calls = len(self.env.tracker.calls)
        # Never judged before the read, whoever calls.
        self.assertIsNone(rec._record_directive(
            {'tid': THIRD, 'epoch': None, 'generation': None,
             'precheck': True}, _got(merge='on-all-children-done', uat='epic')))
        with mock.patch.object(rec, '_open', faulted):
            rec.first_dispatch(RTID, 3, self.env.obs([], whole=True))
            rec.drain_once()
            # A fault before the first read: today's inputs, no wait (D4).
            self.assertEqual(rec.directive_precheck(THIRD), (True, ''))
            rec.drain_once()
        with mock.patch.object(rec, '_open',
                               lambda: setattr(rec, 'state', 'opening')):
            # Busy before the first read: the dispatch waits, nothing is
            # answered from memory.
            rec.state = 'opening'
            self.assertEqual(rec.directive_precheck(THIRD), (False, ''))
            rec.drain_once()
            self.assertEqual(rec.directive_precheck(THIRD), (False, ''))
        self.assertEqual(len(self.env.tracker.calls), calls)
        self.assertNotIn(THIRD, rec._directive_prechecked)
        rec.state = 'closed'
        rec.drain_once()
        self.assertGreater(len(self.env.tracker.calls), calls)
        entry = rec.directive_of(EPIC)
        self.assertEqual(entry['effective']['fields']['merge_policy'],
                         'manual')
        self.assertIsNotNone(rec.directive_pending_of(EPIC))
        self.assertEqual([n['how'] for n in self.env.notes_of(
            f.TOPIC_DIRECTIVE_EFFECTIVE)], [f.HOW_TIGHTENED])
        again = self.restart()
        again.drain_once()
        self.assertEqual(again.directive_of(EPIC)['effective']['fields'][
            'merge_policy'], 'manual')

    # B1-M4 / SEC-1: an epic dropped from memory comes back as it was.

    def test_m4_a_pruned_tightened_epic_seen_again_loose_is_held(self):
        _manifest(self.env, merge='on-all-children-done')
        self.answer(RTID, _got(merge='on-all-children-done'),
                    _got(merge='manual'))
        self.answer(OTHER, _got('absent', epic='E-2'))
        self.answer(THIRD, _got('absent', epic='E-3'))
        self.answer(FOURTH, _got(merge='on-all-children-done'))
        with mock.patch.object(f, 'DIRECTIVE_EPICS_LIMIT', 2):
            self.dispatch()
            self.reap()                                  # tightened
            self.rec.forget(RTID)
            self.rec.drain_once()
            self.dispatch(OTHER)
            self.rec.forget(OTHER)
            self.rec.drain_once()
            self.dispatch(THIRD)                         # E-1 pruned
            self.assertIsNone(self.rec.directive_of(EPIC))
            self.assertEqual(self.rec.health()['directive_tombs'], 1)
            self.dispatch(FOURTH)                        # E-1 again, loose
            self.assertEqual(self.rec.directive_of(EPIC)['effective'][
                'fields']['merge_policy'], 'manual')
            self.assertIsNotNone(self.rec.directive_pending_of(EPIC))
            self.step()
            self.assertTrue(self.held(FOURTH))
            self.assertEqual(self.env.facts_file_of(FOURTH)[
                'CONTROL_MERGE_POLICY'], 'manual')
            # The rebuild follows the same rule.
            again = self.restart()
            again.drain_once()
            self.assertEqual(again.directive_of(EPIC)['effective'][
                'fields']['merge_policy'], 'manual')
            self.assertIsNotNone(again.directive_pending_of(EPIC))

    def test_m4_queued_and_waiting_epics_are_kept_at_a_prune(self):
        # A queued ticket (not held) whose dispatch fetch named E-1.
        _manifest(self.env, merge='manual')
        self.sup.queue(RTID)
        self.answer(RTID, _got())
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))
        self.step()
        self.answer(OTHER, _got('absent', epic='E-2'))
        with mock.patch.object(f, 'DIRECTIVE_EPICS_LIMIT', 1):
            self.dispatch(OTHER)
        self.assertIsNotNone(self.rec.directive_of(EPIC))
        self.assertEqual(self.rec.health()['directive_pruned'], 0)

    # B1-S3: the dispatch wait is bounded.

    def test_s3_the_dispatch_wait_is_bounded(self):
        self.rec._directive_read = lambda tid, timeout: None
        self.rec.drain_once()   # the ledger's first read (else: unread)
        self.assertTrue(self.rec._loaded_once)
        self.sup.queue(RTID)
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        # The drain never runs (wedged).
        self.env.clock.now += f.DIRECTIVE_WAIT_BOUND_SECS - 1
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.env.clock.now += 1
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))
        self.assertEqual(self.rec.health()['directive_wait_bounded'], 1)
        self.assertEqual(self.rec.directive_health()['wait_bounded'], 1)
        self.assertEqual(len([ln for ln in self.env.lines
                              if 'had no answer' in ln]), 1)

    # Nit: a per-epic daily cap on `directive-malformed` notes.

    def test_malformed_notes_are_capped_per_epic_and_day(self):
        _manifest(self.env, merge='manual')
        n = f.DIRECTIVE_MALFORMED_PER_DAY + 2
        self.answer(RTID, _got(), *[_malformed(f'{i:064x}') for i in
                                    range(n)])
        self.dispatch()
        for gen in range(2, n + 2):
            self.reap(gen=gen)
        self.assertEqual(len(self.env.notes_of(f.TOPIC_DIRECTIVE_MALFORMED)),
                         f.DIRECTIVE_MALFORMED_PER_DAY)
        self.assertEqual(self.rec.health()['directive_malformed_over'], 2)

    # Item 7: the merge skip judges by the hold's own epic.

    def test_the_merge_skip_follows_the_hold_epic(self):
        self._queued_held()
        # The ticket never ran: no recorded link, only the pause's epic.
        self.assertIsNone(self.rec.index.tickets[RTID].directive
                          if RTID in self.rec.index.tickets else None)
        found = self.rec.directive_merge_pending(RTID)
        self.assertEqual(found[0], EPIC)


class ReviewB2(_B1):
    """The review of 6b-B2 and the B1 fixes (review-6b.md): B2-M2 and
    SEC-3 (a done run's link never outranks the tracker's parent), B2-S3
    (a stopped or cancelled held ticket out of scope is released), B2-S4
    (the dashboard row names the pause's epic) and the wait-bound nit.
    The first two cases are the reviewer's probes."""

    E2 = 'E-2'
    LOOSE = 'on-all-children-done'

    def always(self, tid, answer):
        self.env.tracker.answers[tid] = answer

    def interval(self):
        self.env.clock.now += self.rec._directive_secs + 1

    def _loose2(self, **kw):
        return _got(epic=self.E2, branch='epic/e-2', **kw)

    def _done_in_e1_then_e2_pending(self):
        # E-1: manual, as its manifest. E-2: loosened by another child.
        _manifest(self.env, merge='manual')
        _manifest(self.env, merge='manual', branch='epic/e-2', epic=self.E2)
        self.answer(RTID, _got())
        self.dispatch()
        self.rec.terminal(RTID, 1, 'done')
        self.rec.drain_once()
        self.answer(FOURTH, self._loose2(merge=self.LOOSE))
        self.dispatch(FOURTH, gen=5)
        self.assertIsNotNone(self.rec.directive_pending_of(self.E2))
        self.assertIsNone(self.rec.directive_pending_of(EPIC))

    # B2-M2: the dispatch check of a re-parented ticket.

    def test_m2_precheck_uses_the_trackers_epic_over_a_done_runs_link(self):
        self._done_in_e1_then_e2_pending()
        # RTID is re-parented to E-2 in the tracker and queued again.
        self.sup.queue(RTID)
        self.always(RTID, self._loose2(merge=self.LOOSE))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertEqual(self.rec.directive_precheck(RTID), (True, self.E2))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.assertTrue(self.held())
        self.assertEqual(self.sup._control_holds.pause_ref(RTID), self.E2)
        # The level step keeps it held for E-2 (its view's link too).
        self.step()
        self.assertTrue(self.held())

    def test_m2_the_level_step_holds_a_queued_re_parented_ticket(self):
        # No pause yet (a lost hold file, P26): the level step's view
        # judges the queued ticket by the tracker's epic too.
        self._done_in_e1_then_e2_pending()
        self.sup.queue(RTID)
        self.always(RTID, self._loose2(merge=self.LOOSE))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertFalse(self.held())
        self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.sup._control_holds.pause_ref(RTID), self.E2)

    def test_m2_a_pending_recorded_link_still_holds(self):
        # Either epic with a change holds: the done run's epic waits, the
        # tracker names a settled one.
        _manifest(self.env, merge='manual')
        _manifest(self.env, merge='manual', branch='epic/e-2', epic=self.E2)
        self.answer(RTID, _got())
        self.dispatch()
        self.rec.terminal(RTID, 1, 'done')
        self.rec.drain_once()
        self.answer(FOURTH, _got(merge=self.LOOSE))
        self.dispatch(FOURTH, gen=5)
        self.assertIsNotNone(self.rec.directive_pending_of(EPIC))
        self.sup.queue(RTID)
        self.always(RTID, self._loose2(merge='manual'))
        self.sup._directive_dispatch_wait_locked(RTID)
        self.rec.drain_once()
        self.assertEqual(self.rec.directive_precheck(RTID), (True, EPIC))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))

    def test_m2_a_settled_re_parent_answers_the_fetched_epic(self):
        _manifest(self.env, merge='manual')
        _manifest(self.env, merge='manual', branch='epic/e-2', epic=self.E2)
        self.answer(RTID, _got())
        self.dispatch()
        self.rec.terminal(RTID, 1, 'done')
        self.rec.drain_once()
        self.sup.queue(RTID)
        self.always(RTID, self._loose2(merge='manual'))
        self.sup._directive_dispatch_wait_locked(RTID)
        self.rec.drain_once()
        self.assertEqual(self.rec.directive_precheck(RTID), (True, self.E2))
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))

    # SEC-3: a done run releases only out of scope, and never while the
    # pause's own epic waits.

    def test_sec3_a_done_run_is_not_released_while_queued(self):
        self._done_in_e1_then_e2_pending()
        # Held for E-2 (a hold made at an earlier dispatch wait).
        seq = self.rec.directive_pending_of(self.E2)
        self.sup._control_holds.record(RTID, hm.DIRECTIVE_CHANGED,
                                       hm.evidence_directive(self.E2, *seq))
        self.sup.queue(RTID)
        self.always(RTID, self._loose2(merge=self.LOOSE))
        self.step()
        self.assertEqual(self.sup._control_holds.pause_ref(RTID), self.E2)
        self.assertTrue(self.held())
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.step()
        self.assertTrue(self.held())

    def test_sec3_a_done_run_out_of_scope_waits_for_its_epic(self):
        self._done_in_e1_then_e2_pending()
        seq = self.rec.directive_pending_of(self.E2)
        self.sup._control_holds.record(RTID, hm.DIRECTIVE_CHANGED,
                                       hm.evidence_directive(self.E2, *seq))
        self.always(RTID, self._loose2(merge=self.LOOSE))
        self.step()
        self.interval()
        self.step()
        self.assertTrue(self.held())
        # The tracker puts E-2 back: the hold's own fetch sees it.
        self.always(RTID, self._loose2(merge='manual'))
        self.always(FOURTH, self._loose2(merge='manual'))
        self.interval()
        self.step()
        self.step()
        self.assertIsNone(self.rec.directive_pending_of(self.E2))
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    # B2-S3: a stopped or cancelled held ticket out of scope.

    def _held_then_out_of_scope(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), *[_got(merge=self.LOOSE)] * 20)
        self.dispatch()
        self.reap()
        self.step()
        self.assertTrue(self.held())
        self.notices()

    def test_s3_a_stopped_run_out_of_scope_is_released_and_re_held(self):
        self._held_then_out_of_scope()
        self.rec.terminal(RTID, 3, 'stopped')
        self.rec.drain_once()
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))
        # A re-queue holds it again at the dispatch wait.
        self.sup.queue(RTID)
        self.always(RTID, _got(merge=self.LOOSE))
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.rec.drain_once()
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.assertTrue(self.held())

    def test_s3_a_stop_survives_a_restart(self):
        self._held_then_out_of_scope()
        self.rec.terminal(RTID, 3, 'stopped')
        self.rec.drain_once()
        self.rec.stop()
        rec = self.env.recorder()
        rec.drain_once()
        self.sup._facts = self.rec = rec
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_s3_a_stopped_run_in_scope_stays_held(self):
        self._held_then_out_of_scope()
        self.rec.terminal(RTID, 3, 'stopped')
        self.rec.drain_once()
        self.sup._control_hold_redrive = {RTID: ('replay', 3, 0, 'exit')}
        self.step()
        self.assertTrue(self.held())

    def test_s3_a_stop_pin_releases_out_of_scope(self):
        self._held_then_out_of_scope()
        self.rec.forget(RTID)
        self.rec.drain_once()
        self.step()
        self.assertTrue(self.held())
        (self.state_dir / 'stop-x.json').write_text(
            json.dumps({'tickets': [RTID]}))
        self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_s3_a_cancelled_ticket_out_of_scope_is_released(self):
        # `/ticket-cancel`: the manifest stage is Canceled, no terminal.
        self._held_then_out_of_scope()
        self.rec.forget(RTID)
        self.rec.drain_once()
        stage = {'stage': 'Review'}
        gate = types.SimpleNamespace(
            _read_ticket_manifest=lambda tid, repos_root='': dict(stage))
        with mock.patch.object(sup_mod, '_gate_hold_mod', gate):
            self.step()
            self.assertTrue(self.held())
            stage['stage'] = 'Canceled'
            self.step()     # read at most once a minute
            self.assertTrue(self.held())
            self.sup._directive_ended_seen.clear()
            self.step()
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    def test_cnit_manifest_reads_are_bounded_per_minute(self):
        # Review of 6b-C (nit): at most DIRECTIVE_ENDED_READS_MAX helper
        # reads per DIRECTIVE_ENDED_CHECK_SECS; the rest wait, the
        # longest unread first.
        reads = []
        gate = types.SimpleNamespace(
            _read_ticket_manifest=lambda tid, repos_root='': (
                reads.append(tid) or {'stage': 'Review'}))
        tids = {f'EP-{n}' for n in range(100, 125)}
        cap = sup_mod.DIRECTIVE_ENDED_READS_MAX
        now = [1000.0]
        with mock.patch.object(sup_mod, '_gate_hold_mod', gate), \
                mock.patch.object(sup_mod.time, 'time', lambda: now[0]):
            self.sup._directive_paused_ended(tids)
            self.assertEqual(len(reads), cap)
            self.sup._directive_paused_ended(tids)
            self.assertEqual(len(reads), cap)
            now[0] += sup_mod.DIRECTIVE_ENDED_CHECK_SECS
            self.sup._directive_paused_ended(tids)
            self.assertEqual(len(reads), 2 * cap)
            # The second window read tickets the first did not.
            self.assertEqual(len(set(reads)), 2 * cap)
            now[0] += sup_mod.DIRECTIVE_ENDED_CHECK_SECS
            self.sup._directive_paused_ended(tids)
        self.assertEqual(set(reads), tids)

    def test_s3_a_cancelled_ticket_in_scope_stays_held(self):
        self._held_then_out_of_scope()
        gate = types.SimpleNamespace(
            _read_ticket_manifest=lambda tid, repos_root='': {
                'stage': 'Canceled'})
        with mock.patch.object(sup_mod, '_gate_hold_mod', gate):
            self.step()     # still active
        self.assertTrue(self.held())

    # B2-S4: the dashboard row's epic.

    def test_s4_a_ticket_held_at_dispatch_names_its_epic(self):
        _manifest(self.env, merge='manual')
        self.sup.queue(RTID)
        self.always(RTID, _got(merge=self.LOOSE))
        self.sup._directive_dispatch_wait_locked(RTID)
        self.rec.drain_once()
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.step()
        self.assertEqual(self.rec.directive_epic_of(RTID), '')
        row_of = types.MethodType(
            sup_mod.Supervisor._control_hold_status_row, self.sup)
        (held,) = self.sup._control_holds.health()['held']
        self.assertEqual(row_of(held)['epic'], EPIC)

    def test_s4_the_pause_epic_comes_before_the_link(self):
        self._done_in_e1_then_e2_pending()
        seq = self.rec.directive_pending_of(self.E2)
        self.sup._control_holds.record(RTID, hm.DIRECTIVE_CHANGED,
                                       hm.evidence_directive(self.E2, *seq))
        self.assertEqual(self.rec.directive_epic_of(RTID), EPIC)
        row_of = types.MethodType(
            sup_mod.Supervisor._control_hold_status_row, self.sup)
        (held,) = self.sup._control_holds.health()['held']
        self.assertEqual(row_of(held)['epic'], self.E2)

    # Nit: the wait bound before the ledger's first read.

    def test_nit_the_bound_before_the_first_read_says_so(self):
        self.rec._loaded_once = False
        self.sup.queue(RTID)
        self.assertTrue(self.sup._directive_dispatch_wait_locked(RTID))
        self.env.clock.now += f.DIRECTIVE_WAIT_BOUND_SECS
        self.assertFalse(self.sup._directive_dispatch_wait_locked(RTID))
        self.assertEqual(self.rec.health()['directive_wait_unread'], 1)
        self.assertEqual(self.rec.health()['directive_wait_bounded'], 0)
        self.assertEqual(self.rec.directive_health()['wait_unread'], 1)
        self.assertEqual(len([ln for ln in self.env.lines
                              if 'ledger not read' in ln]), 1)


class EndToEnd(unittest.TestCase):
    """Through the real supervisor (`FactsHarness`): a queued child of an
    epic whose first sight is looser than its manifest (none here) is held
    at dispatch, its entry stays, and a put-back in the tracker releases
    it with no person: the next queue pass dispatches it."""

    def test_held_at_dispatch_then_released_by_a_put_back(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            clock = [50_000.0]
            h.rec._clock = lambda: clock[0]
            h.sup._control_holds._now = lambda: clock[0]
            answers = [_got(), _got('absent')]
            calls = []

            def fetch(tid, timeout):
                calls.append(tid)
                return answers.pop(0) if len(answers) > 1 else answers[0]

            h.rec._directive_read = fetch
            _run(h, script[:1])                        # seed
            h.queue()
            self.assertIsNone(h.sup._children.get(ct.TID))
            self.assertEqual([e['tid'] for e in sup_mod._read_queue_entries(
                h.state_dir)], [ct.TID])
            self.assertEqual(h.sup._control_holds.pause_code(ct.TID),
                             hm.DIRECTIVE_CHANGED)
            h.sup._control_hold_pass()
            h.drain()
            with h.sup._state_lock:
                h.sup._consume_queue_locked()
            self.assertIsNone(h.sup._children.get(ct.TID))
            # The tracker is put back: the queued ticket's answer is
            # fetched again after the check interval, and the next pass
            # releases it.
            clock[0] += 301
            h.sup._control_hold_pass()
            h.drain()
            h.sup._control_hold_pass()
            self.assertFalse(h.sup._control_holds.is_held(ct.TID))
            with h.sup._state_lock:
                h.sup._consume_queue_locked()
            h.sup._drain_offlock()
            self.assertIsNotNone(h.sup._children.get(ct.TID))
            # The dispatch's own fetch (forced) follows at the next drain.
            self.assertEqual(calls, [ct.TID, ct.TID])
            h.drain()
            self.assertEqual(calls, [ct.TID, ct.TID, ct.TID])
            self.assertFalse(h.sup._control_holds.is_held(ct.TID))


# ════════════════════════════════════════════════════════════════════════
# Review of 6b-D (review-6b.md): D-S2, a first sight compared with no
# readable epic manifest is never `verified` before a confirm; D-S3, a
# tightening keeps a person's confirm.
# ════════════════════════════════════════════════════════════════════════

class ReviewD(unittest.TestCase):
    """The index rule (`directive_apply`), live and rebuilt alike."""

    def setUp(self):
        self.records = []
        self.index = f.FactsIndex()

    def note(self, topic, ext):
        record = {'kind': 'note', 'topic': topic, 'ext': ext,
                  'seq': len(self.records) + 1}
        self.records.append(record)
        self.index.add(record)
        return record['seq']

    def values(self):
        facts = self.index.ticket(TID)
        facts.directive = {'epic': EPIC}
        return self.index.directive_values(facts)

    def rebuilt(self):
        index = f.FactsIndex()
        for record in self.records:
            index.add(record)
        facts = index.ticket(TID)
        facts.directive = {'epic': EPIC}
        return (index.directive_values(facts),
                f.directive_entry_from_records(self.records, EPIC))

    def confirm(self, first, loose):
        opened = self.note(f.TOPIC_DIRECTIVE, _seen(
            loose, source=f.DIRECTIVE_CHANGED, previous=first['sha256']))
        self.note(f.TOPIC_DIRECTIVE_EFFECTIVE, _effective(
            loose, f.HOW_CONFIRMED, episode=opened, decision_seq=opened + 1))

    def test_ds3_a_tightening_keeps_a_confirmed_uat_epic(self):
        oacd = 'on-all-children-done'
        first = _rec(merge=oacd, uat='per-ticket')
        self.note(f.TOPIC_DIRECTIVE, _seen(first, compared=f.KIND_SAME))
        loose = _rec(merge=oacd, uat='epic')
        self.confirm(first, loose)
        self.assertTrue(self.values()['confirmed'])
        tight = _rec(merge='manual', uat='epic')
        self.note(f.TOPIC_DIRECTIVE, _seen(
            tight, source=f.DIRECTIVE_CHANGED, previous=loose['sha256']))
        self.note(f.TOPIC_DIRECTIVE_EFFECTIVE, _effective(
            tight, f.HOW_TIGHTENED, previous=loose['sha256']))
        want = {'state': f.DIRECTIVE_VERIFIED, 'merge_policy': 'manual',
                'uat_policy': 'epic', 'integration': 'epic/e-1',
                'confirmed': True, 'epic': EPIC}
        self.assertEqual(self.values(), want)
        values, entry = self.rebuilt()
        self.assertEqual(values, want)
        self.assertTrue(entry['confirmed'])
        self.assertEqual(entry['how'], f.HOW_TIGHTENED)

    def test_ds3_a_looser_tightened_note_is_not_confirmed(self):
        # A `tightened` note whose record is looser than the confirmed one
        # (never written by fleetd) does not carry the confirm over.
        first = _rec(merge='manual', uat='per-ticket')
        self.note(f.TOPIC_DIRECTIVE, _seen(first, compared=f.KIND_SAME))
        loose = _rec(merge='on-all-children-done', uat='per-ticket')
        self.confirm(first, loose)
        self.assertTrue(self.values()['confirmed'])
        looser = _rec(merge='on-all-children-done', uat='epic')
        self.note(f.TOPIC_DIRECTIVE_EFFECTIVE, _effective(
            looser, f.HOW_TIGHTENED, previous=loose['sha256']))
        self.assertFalse(self.values()['confirmed'])
        self.assertFalse(self.rebuilt()[0]['confirmed'])

    def test_ds3_an_unconfirmed_tightening_stays_unconfirmed(self):
        first = _rec(merge='on-all-children-done', uat='epic')
        self.note(f.TOPIC_DIRECTIVE, _seen(first, compared=f.KIND_SAME))
        tight = _rec(merge='manual', uat='epic')
        self.note(f.TOPIC_DIRECTIVE_EFFECTIVE, _effective(
            tight, f.HOW_TIGHTENED, previous=first['sha256']))
        self.assertFalse(self.values()['confirmed'])

    def test_ds2_no_manifest_read_is_unverified_until_a_confirm(self):
        for status in f.MANIFEST_NOT_READ:
            for kind in (f.KIND_SAME, f.KIND_TIGHTEN, f.KIND_LOOSEN):
                with self.subTest(status=status, kind=kind):
                    self.setUp()
                    first = _rec(merge='on-all-children-done')
                    ext = _seen(first, compared=kind)
                    ext['manifest'] = status
                    self.assertTrue(f.directive_ext_ok(ext))
                    self.note(f.TOPIC_DIRECTIVE, ext)
                    if kind == f.KIND_LOOSEN:
                        self.note(f.TOPIC_DIRECTIVE_EFFECTIVE, _effective(
                            f.absent_directive(), f.HOW_MANIFEST))
                    want = {'state': f.DIRECTIVE_UNVERIFIED,
                            'merge_policy': '', 'uat_policy': '',
                            'integration': '', 'confirmed': False,
                            'epic': ''}
                    self.assertEqual(self.values(), want)
                    self.assertEqual(self.rebuilt()[0], want)
                    if kind == f.KIND_LOOSEN:
                        continue
                    # A tightening keeps it unverified.
                    tight = _rec(merge='manual', uat='per-ticket')
                    self.note(f.TOPIC_DIRECTIVE_EFFECTIVE, _effective(
                        tight, f.HOW_TIGHTENED, previous=first['sha256']))
                    self.assertEqual(self.values(), want)
                    self.assertEqual(self.rebuilt()[0], want)
        # A person's confirm makes it verified.
        self.setUp()
        absent = f.absent_directive()
        ext = _seen(_rec(), compared=f.KIND_LOOSEN)
        ext['manifest'] = f.MANIFEST_MISSING
        self.note(f.TOPIC_DIRECTIVE, ext)
        self.note(f.TOPIC_DIRECTIVE_EFFECTIVE, _effective(
            absent, f.HOW_MANIFEST))
        self.confirm(absent, _rec(merge='on-all-children-done'))
        got = self.values()
        self.assertEqual((got['state'], got['merge_policy'], got['confirmed']),
                         (f.DIRECTIVE_VERIFIED, 'on-all-children-done', True))
        self.assertEqual(self.rebuilt()[0], got)

    def test_ds2_the_manifest_key_is_checked(self):
        ext = _seen(_rec(), compared=f.KIND_SAME)
        for bad in ('ok', 'gone', None, 3):
            with self.subTest(bad=bad):
                self.assertFalse(f.directive_ext_ok(dict(ext, manifest=bad)))
        # Only with `compared`.
        no_compare = _seen(_rec())
        self.assertFalse(f.directive_ext_ok(
            dict(no_compare, manifest=f.MANIFEST_MISSING)))


class ReviewDRecorder(_B1):
    """D-S2 through the recorder: the first sight says why no manifest
    was read, and the facts file says `unverified`."""

    def test_ds2_a_missing_manifest_is_unverified_and_a_loosening_holds(self):
        self.env.no_manifest(EPIC)
        self.answer(RTID, _got(merge='on-all-children-done'))
        self.dispatch()
        (seen,) = self.env.directive_notes()
        self.assertEqual(seen['manifest'], f.MANIFEST_MISSING)
        self.assertEqual(seen['compared'], f.KIND_LOOSEN)
        got = self.env.facts_file()
        self.assertEqual(got['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_UNVERIFIED)
        self.assertEqual(got['CONTROL_MERGE_POLICY'], '')
        self.assertEqual(got['CONTROL_DIRECTIVE_EPIC'], '')
        self.assertIsNotNone(self.rec.directive_pending_of(EPIC))
        # The rebuild agrees.
        self.rec.stop()
        again = self.env.recorder()
        again.drain_once()
        self.assertEqual(again.merge_facts(RTID)['directive']['state'],
                         f.DIRECTIVE_UNVERIFIED)

    def test_ds2_a_same_compare_with_an_unreadable_manifest(self):
        path = self.env.manifest_path(EPIC)
        path.write_text('{not json')
        self.answer(RTID, _got('absent'))
        self.dispatch()
        (seen,) = self.env.directive_notes()
        self.assertEqual(seen['compared'], f.KIND_SAME)
        self.assertEqual(seen['manifest'], f.MANIFEST_UNREADABLE)
        self.assertEqual(self.env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_UNVERIFIED)
        self.assertIsNone(self.rec.directive_pending_of(EPIC))

    def test_ds2_a_readable_manifest_has_no_manifest_key(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(merge='manual'))
        self.dispatch()
        (seen,) = self.env.directive_notes()
        self.assertNotIn('manifest', seen)
        got = self.env.facts_file()
        self.assertEqual(got['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)
        self.assertEqual(got['CONTROL_DIRECTIVE_EPIC'], EPIC)


class WholePRReview(_B1):
    """The whole-PR review of #1014 (review-6b.md, head ce40aa3d)."""

    def always(self, tid, answer):
        self.env.tracker.answers[tid] = answer

    def interval(self):
        self.env.clock.now += self.rec._directive_secs + 1

    def _two_waiting_held(self):
        # Two children of E-1, both held and not active (each waits on a
        # put-off job).
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.answer(OTHER, _got(merge='on-all-children-done'))
        self.dispatch(OTHER)
        self.step()
        self.assertTrue(self.held(RTID) and self.held(OTHER))
        self.rec.forget(RTID)
        self.rec.forget(OTHER)
        self.rec.drain_once()
        self.sup._control_hold_redrive = {RTID: ('replay', 2, 0, 'exit'),
                                          OTHER: ('replay', 2, 0, 'exit')}

    def _released_within_two_intervals(self):
        calls = []
        for _ in range(2):
            self.interval()
            self.step()
            self.step()
            calls.append(self.env.tracker.calls[-1])
        self.assertEqual(calls, [RTID, OTHER])
        self.assertIsNone(self.rec.directive_pending_of(EPIC))
        self.assertFalse(self.sup._control_holds.is_held(OTHER))
        self.assertFalse(self.sup._control_holds.is_held(RTID))

    # PR-S1: the hold's refetch goes round the epic's tickets.

    def test_pr_s1_a_re_parented_waiting_ticket_does_not_block_a_put_back(
            self):
        self._two_waiting_held()
        self.always(RTID, _got(epic='E-9'))
        self.always(OTHER, _got())
        self._released_within_two_intervals()

    def test_pr_s1_a_failing_waiting_ticket_does_not_block_a_put_back(self):
        self._two_waiting_held()
        self.always(RTID, None)
        self.always(OTHER, _got())
        self._released_within_two_intervals()

    def test_pr_s1_the_stamps_are_pruned_with_their_tickets(self):
        self._two_waiting_held()
        self.assertIn(RTID, self.rec._directive_tid_fetched)
        self.sup._control_holds.release(RTID, hm.DIRECTIVE_CHANGED)
        self.sup._control_holds.release(OTHER, hm.DIRECTIVE_CHANGED)
        self.sup._control_hold_redrive = {}
        self.step()
        with self.rec._lock:
            self.rec._prune_directive()
        self.assertEqual(self.rec._directive_tid_fetched, {})

    # PR-S2: the start notice is not lost to the hourly budget.

    def test_pr_s2_a_start_notice_the_budget_refused_is_sent_later(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.notices()
        # The epic's hourly budget is spent (parent moves, say).
        with self.rec._lock:
            for i in range(f.DIRECTIVE_NOTICES_PER_HOUR):
                self.rec._directive_notice_locked(EPIC, f'move {i}',
                                                  self.env.clock.now)
        self.notices()
        self.reap()
        self.step()
        self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.notices(), [])     # refused, not marked sent
        self.env.clock.now += 3601
        self.step()
        self.step()
        got = self.notices()
        self.assertEqual(len(got), 1, got)
        self.assertTrue(got[0][1].startswith('DIRECTIVE_CHANGED'), got)
        # One per epic and episode.
        self.step()
        self.step()
        self.assertEqual(self.notices(), [])
        self.assertEqual(self.rec.health()['directive_holds'], 1)

    def test_fu_n1_a_restart_before_the_budget_frees_still_tells(self):
        # Follow-up FU-N1: the start notice waits for the spent budget and
        # fleetd restarts inside that hour. The hold note is in the ledger
        # (told before), so the new process sends one "still held" notice
        # for the epic, and only one.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.notices()
        with self.rec._lock:
            for i in range(f.DIRECTIVE_NOTICES_PER_HOUR):
                self.rec._directive_notice_locked(EPIC, f'move {i}',
                                                  self.env.clock.now)
        self.notices()
        self.reap()
        self.step()
        self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.notices(), [])
        self.assertEqual(len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD)), 1)
        self.rec.stop()
        rec = self.env.recorder()
        rec.start_tickets([(RTID, 2, self.env.obs([]), 'STEP_2')])
        self.env.tracker.answers[RTID] = [_got(merge='on-all-children-done')]
        rec.drain_once()
        self.rec = self.sup._facts = rec
        self.env.clock.now += 60
        self.step()
        self.step()
        got = self.notices()
        self.assertEqual(len(got), 1, got)
        self.assertTrue(got[0][1].startswith(
            'Still held after a fleetd restart: DIRECTIVE_CHANGED'), got)
        self.step()
        self.step()
        self.assertEqual(self.notices(), [])
        self.assertEqual(len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD)), 1)
        self.assertEqual(self.rec.health()['directive_holds'], 0)

    def _restart_rec(self):
        self.rec.stop()
        rec = self.env.recorder()
        rec.start_tickets([(RTID, 2, self.env.obs([]), 'STEP_2')])
        self.env.tracker.answers[RTID] = [_got(merge='on-all-children-done')]
        rec.drain_once()
        self.rec = self.sup._facts = rec

    def _crash_loop(self, restarts=20):
        """Restart fleetd `restarts` times, 30 s apart; the notices the
        loop sent."""
        sent = []
        for _ in range(restarts):
            self._restart_rec()
            self.env.clock.now += 30
            self.step()
            self.step()
            sent += self.notices()
        return sent

    def test_fu_n1_a_crash_loop_tells_the_hold_once(self):
        # Review of the follow-up (FU-N1): the start notice went out and a
        # `directive-hold-told` note records it, so twenty restarts within
        # ten minutes send no "still held" notice at all.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.step()
        self.assertTrue(self.held())
        first = self.notices()
        self.assertEqual(len(first), 1, first)
        self.assertTrue(first[0][1].startswith('DIRECTIVE_CHANGED'), first)
        (told,) = self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD)
        (hold,) = self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD)
        self.assertEqual(told['epic'], EPIC)
        self.assertEqual(told['episode'], hold['episode'])
        self.assertEqual(self._crash_loop(), [])
        self.assertTrue(self.held())
        self.assertEqual(len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD)), 1)
        self.assertEqual(
            len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD)), 1)

    def test_fu_n1_a_crash_loop_after_a_refused_start_tells_once(self):
        # The start notice waited for the spent budget when fleetd stopped:
        # the first restart sends one "still held" notice and records it;
        # the rest of the loop sends nothing.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.notices()
        with self.rec._lock:
            for i in range(f.DIRECTIVE_NOTICES_PER_HOUR):
                self.rec._directive_notice_locked(EPIC, f'move {i}',
                                                  self.env.clock.now)
        self.notices()
        self.reap()
        self.step()
        self.step()
        self.assertTrue(self.held())
        self.assertEqual(self.notices(), [])
        self.assertEqual(
            self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD), [])
        self.env.clock.now += 60
        sent = self._crash_loop()
        self.assertEqual(len(sent), 1, sent)
        self.assertTrue(sent[0][1].startswith(
            'Still held after a fleetd restart: DIRECTIVE_CHANGED'), sent)
        self.assertEqual(
            len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD)), 1)

    def test_m1_a_notice_not_sent_is_told_after_a_restart(self):
        # Review M1 of #1015: the notifier did not run (no script, an
        # OSError, a timeout). No told note is written, the notice is tried
        # MERGE_NOTICE_TRIES times, and a restart sends exactly one "still
        # held" notice, which is then recorded.
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.notify_ok = False
        self.step()
        self.step()
        self.assertTrue(self.held())
        tried = []
        for _ in range(sup_mod.MERGE_NOTICE_TRIES + 2):
            tried += self.notices()
            self.step()
        self.assertEqual(len(tried), sup_mod.MERGE_NOTICE_TRIES, tried)
        self.assertTrue(all(t.startswith('DIRECTIVE_CHANGED')
                            for _e, t in tried), tried)
        self.assertEqual(self.sup._facts_notice_retry, [])
        self.assertEqual(
            self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD), [])
        self.notify_ok = True
        self.env.clock.now += 60
        sent = self._crash_loop(restarts=3)
        self.assertEqual(len(sent), 1, sent)
        self.assertTrue(sent[0][1].startswith(
            'Still held after a fleetd restart: DIRECTIVE_CHANGED'), sent)
        self.assertEqual(
            len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD)), 1)

    def test_m1_a_send_that_fails_once_is_retried_and_then_told(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.step()
        self.notify_ok = False
        self.assertEqual(len(self.notices()), 1)
        self.assertEqual(
            self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD), [])
        self.notify_ok = True
        again = self.notices()
        self.assertEqual(len(again), 1, again)
        self.assertTrue(again[0][1].startswith('DIRECTIVE_CHANGED'), again)
        self.assertEqual(
            len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD)), 1)
        self.assertEqual(self._crash_loop(restarts=3), [])

    def test_m1_a_sent_notice_is_not_sent_again_on_restart(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.step()
        self.assertEqual(len(self.notices()), 1)
        self.assertEqual(
            len(self.env.notes_of(f.TOPIC_DIRECTIVE_HOLD_TOLD)), 1)
        self.assertEqual(self._crash_loop(restarts=1), [])

    def test_fu_n1_the_told_note_rebuilds(self):
        ext = {'epic': EPIC, 'episode': 7}
        self.assertTrue(f.directive_hold_told_ext_ok(ext))
        self.assertFalse(f.directive_hold_told_ext_ok(dict(ext, x=1)))
        self.assertFalse(f.directive_hold_told_ext_ok(dict(ext, episode='7')))
        self.assertFalse(f.directive_hold_told_ext_ok({'epic': EPIC}))
        self.assertIn(f.TOPIC_DIRECTIVE_HOLD_TOLD, f.NOTE_TOPICS)
        self.assertIn(f.TOPIC_DIRECTIVE_HOLD_TOLD, f.DIRECTIVE_TOPICS)

    def _precheck_move(self, done):
        """A held ticket, no longer active, moved to E-9 and fetched by a
        precheck; `done`: its epoch's `done` is recorded (its run ended).
        The move notices sent, then those of a second fetch."""
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.rec.forget(RTID)
        self.rec.drain_once()
        facts = self.rec.index.tickets[RTID]
        self.assertIsNone(facts.terminal_gen)
        if done:
            facts.terminal_gen = 2
        self.sup._control_hold_redrive = {RTID: ('replay', 2, 0, 'exit')}
        self.notices()
        self.always(RTID, _got(epic='E-9'))
        self.interval()
        self.step()
        self.step()
        first = [t for _e, t in self.notices() if 'parent is now' in t]
        self.interval()
        self.step()
        self.step()
        again = [t for _e, t in self.notices() if 'parent is now' in t]
        return first, again

    def test_fu_n3_a_move_of_a_ticket_with_no_run_is_told_as_such(self):
        # Follow-up FU-N3: a ticket whose run ended (its `done` recorded),
        # fetched by a precheck, moved to another epic. The notice does not
        # say fleetd keeps the old epic's values for it; it is sent once
        # for the move.
        first, again = self._precheck_move(done=True)
        self.assertEqual(first, [
            f'{RTID}: its parent is now epic E-9 (it was epic {EPIC}). '
            f'{RTID} has no run now: fleetd records the move and holds '
            f'nothing for it. When a run of {RTID} starts, fleetd fetches '
            'its directive again.'])
        self.assertEqual(again, [])

    def test_fu_n3_a_held_tickets_unfinished_run_keeps_the_old_values(self):
        # Review of FU-N3: a held ticket that is not active but whose run
        # has not ended (no `done` in its epoch) is told that fleetd keeps
        # the old epic's values for that run, not that it has no run.
        first, again = self._precheck_move(done=False)
        self.assertEqual(first, [
            f'{RTID}: its parent is now epic E-9 (it was epic {EPIC}). '
            f'fleetd keeps epic {EPIC}\'s directive values for the '
            f'unfinished run of {RTID} and holds nothing for the move. A '
            f'new run of {RTID} is judged by the parent the tracker names '
            'then.'])
        self.assertEqual(again, [])

    def test_fu_n3_precheck_running(self):
        self.assertIs(f._precheck_running(None), False)
        facts = f.TicketFacts()
        self.assertEqual(f._precheck_running(facts), f.RUN_UNFINISHED)
        facts.terminal_gen = 3
        self.assertIs(f._precheck_running(facts), False)  # run ended

    def test_fu_n3_a_running_tickets_move_keeps_its_text(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(epic='E-9'))
        self.dispatch()
        self.reap()
        moves = [t for _e, t in self.notices() if 'parent is now' in t]
        self.assertEqual(len(moves), 1, moves)
        self.assertIn(f'fleetd keeps epic {EPIC}\'s directive values for '
                      f'{RTID}', moves[0])

    # N1: a precheck that sees a re-parent records it.

    def test_n1_a_precheck_records_the_move_and_the_rebuild_agrees(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.rec.forget(RTID)
        self.rec.drain_once()
        self.sup._control_hold_redrive = {RTID: ('replay', 2, 0, 'exit')}
        self.always(RTID, _got(epic='E-9'))
        self.interval()
        self.step()
        self.step()
        (note,) = self.env.notes_of(f.TOPIC_DIRECTIVE_PARENT)
        note.pop('intent')
        self.assertEqual(note, {'ticket': RTID, 'from_epic': EPIC,
                                'to_epic': 'E-9', 'generation': None})
        self.assertEqual(self.rec.index.tickets[RTID].directive_parent,
                         'E-9')
        self.rec.stop()
        again = self.env.recorder()
        again.drain_once()
        self.assertEqual(again.index.tickets[RTID].directive_parent, 'E-9')
        again.stop()
        # Back under E-1: a move back, on both paths.
        self.rec = self.sup._facts = self.env.recorder()
        self.rec.drain_once()
        self.always(RTID, _got(merge='on-all-children-done'))
        self.interval()
        self.step()
        self.step()
        moves = self.env.notes_of(f.TOPIC_DIRECTIVE_PARENT)
        self.assertEqual([m['to_epic'] for m in moves], ['E-9', EPIC])
        self.assertIsNone(self.rec.index.tickets[RTID].directive_parent)
        self.rec.stop()
        again = self.env.recorder()
        again.drain_once()
        self.assertIsNone(again.index.tickets[RTID].directive_parent)
        again.stop()

    # N4: the release line says when a kept timed pause still holds.

    def test_n4_the_release_line_names_a_timed_pause_that_still_holds(self):
        _manifest(self.env, merge='manual')
        self.answer(RTID, _got(), _got(merge='on-all-children-done'))
        self.dispatch()
        self.reap()
        self.step()
        self.assertTrue(self.held())
        self.always(RTID, _got())
        self.interval()
        self.sup._control_holds.record(RTID, hm.MODE_LOOSENED, ('auto',))
        out = []
        with mock.patch('builtins.print',
                        lambda *a, **k: out.append(' '.join(map(str, a)))):
            self.step()
            self.step()
        line = [x for x in out if 'directive hold ended' in x]
        self.assertEqual(len(line), 1, out)
        self.assertIn('stays paused by its timed pause until', line[0])
        self.assertNotIn('the ticket resumes', line[0])
        self.assertTrue(self.sup._control_holds.is_held(RTID))
        self.assertEqual(self.sup._control_holds.pause_code(RTID),
                         hm.MODE_LOOSENED)
