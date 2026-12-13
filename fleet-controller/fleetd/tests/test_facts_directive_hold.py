"""The directive model (control-recorded-facts, slice 6b-A, design revision
13; plan-6b.md 3.1, 3.2, 3.3, 3.10, 3.12 and its addendum).

Slice 6b-A is the model only, with no wiring: how two directives compare
(`directive_change_kind`), the control-side read of the epic manifest
(`read_epic_manifest`), the index's per-epic state (`effective`, `pending`,
`confirmed`) rebuilt from the ledger notes by one rule
(`directive_apply`), the new note topics and their ext checks, the epic
limit (`prune_directives`), and the facts-file values
(`CONTROL_DIRECTIVE_STATE`, `CONTROL_DIRECTIVE_CONFIRMED`).

Later sub-slices add cases here (B1: detection and the hold; B2: merge
skip, health).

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
            'uat_policy': '', 'integration': '', 'confirmed': False})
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
        for change in ({'to_epic': EPIC}, {'from_epic': ''},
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
            'confirmed': False})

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
