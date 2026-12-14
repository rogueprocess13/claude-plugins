"""The directive as a fact (control-recorded-facts, slice 6a, design D8).

fleetd fetches a ticket's parent epic and its Branch Directive through the
`directive-fetch` helper row and reads the output as data
(`facts.parse_directive`). Each epic's directive is recorded once, at its
first sight, as an `epic-directive` note; a later fetch with other hashed
fields is one more note (`changed`); the ticket's own `directive` fact names
its epic, once per epoch (a re-parented ticket keeps its old epic's link and
values; slice 6b-B1 adds the note and the notice). Slice 6a wrote no
`verified`; since slice 6b-B1 the first good fetch is compared with the
epic manifest and is `verified` (design revision 13). The hold, the
notices and the comparison are tested in `test_facts_directive_hold.py`.

When: the first dispatch of each child always; a later boundary (start, a
reap) and fleetd's merge step (`orchestration.directive_before_merge`) when
the ticket's or its epic's last check is older than
FLEET_DIRECTIVE_CHECK_SECS.

Catalogue ids (design "New tests for the catalogue"): F6 (a fetch that fails
at first sight: `unverified`, no hold). The rest of section 6's ids (T66 H
part, F10, F24b) are slice 6b.

No network: every fetch is a stub (`directive_read`, or `helper.run_helper`
replaced for the `directive-fetch` id only).

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_facts_directive.py -v
"""

import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts as f  # noqa: E402
from fleetd import helper  # noqa: E402
from fleetd import orchestration  # noqa: E402
from fleetd.tests.test_facts import TID, _Env  # noqa: E402

EPIC = 'E-1'
OTHER = 'TST-8'


def _out(state='ok', epic=EPIC, branch='epic/e-1', merge='manual',
         uat='per-ticket', base='develop', sync='none', schema='1'):
    """`directive-fetch.sh`'s output for one answer."""
    if state != 'ok':
        branch = merge = uat = base = sync = schema = ''
    if state == 'no-parent' or state == 'failed':
        epic = ''
    return ''.join(f'{k}={v}\n' for k, v in (
        ('DIRECTIVE_FETCH', state), ('DIRECTIVE_EPIC', epic),
        ('DIRECTIVE_BRANCH', branch), ('DIRECTIVE_MERGE_POLICY', merge),
        ('DIRECTIVE_UAT_POLICY', uat), ('DIRECTIVE_BASE', base),
        ('DIRECTIVE_SYNC_POLICY', sync),
        ('DIRECTIVE_SCHEMA_VERSION', schema)))


class _Tracker:
    """A stub of fleetd's fetch: `answers[tid]` is a parsed answer, None
    (the helper failed) or a list of those, one per fetch."""

    def __init__(self, answers=None):
        self.answers = dict(answers or {})
        self.calls = []

    def __call__(self, tid, timeout):
        self.calls.append(tid)
        answer = self.answers.get(tid)
        if isinstance(answer, list):
            answer = answer.pop(0) if answer else None
        return answer


class _Clock:
    def __init__(self, now=1000.0):
        self.now = now

    def __call__(self):
        return self.now


# The epics a `_DirEnv` gives an epic manifest with no directive.
DIR_ENV_EPICS = ('E-1', 'E-2')


class _DirEnv(_Env):
    def __init__(self, test, tracker=None):
        super().__init__(test)
        self.tracker = tracker if tracker is not None else _Tracker()
        self.clock = _Clock()
        # Review of 6b-D (D-S2): fleetd compares a first sight with an epic
        # manifest it can read, else the record is `unverified`. Each epic
        # these tests name has one with no directive (what a missing one
        # read as before); `no_manifest` takes it away.
        for epic in DIR_ENV_EPICS:
            self.write_manifest(epic, {})

    def manifest_path(self, epic):
        return (self.repos / '.ticket-auto' / 'initiatives' / epic / 'epic'
                / 'manifest.json')

    def write_manifest(self, epic, data):
        path = self.manifest_path(epic)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(data))

    def no_manifest(self, epic):
        self.manifest_path(epic).unlink()

    def recorder(self, fetch=True):
        return f.Recorder(
            self.ledger_dir, self.pending, self.facts_dir,
            repos_root=lambda tid: str(self.repos),
            manifest=lambda tid: self.manifest,
            worker_seen=lambda tid, gen: self.seen.get((tid, gen), False),
            position_of=lambda tid: self.position.get(tid, ''),
            latest_generation=lambda tid: self.latest.get(tid),
            notify=lambda tid, text: self.notices.append((tid, text)),
            log=self.lines.append, threaded=False, clock=self.clock,
            directive_read=self.tracker if fetch else None)

    def facts_file_of(self, tid):
        path = self.facts_dir / f'{tid}.facts'
        if not path.exists():
            return None
        return dict(line.split('=', 1)
                    for line in path.read_text().splitlines())

    def directive_notes(self):
        return self.notes_of(f.TOPIC_DIRECTIVE)

    def link_notes(self):
        return [n for n in self.notes_of(f.TOPIC)
                if n['fact'] == f.FACT_DIRECTIVE]


def _ok(**kw):
    return f.parse_directive(_out(**kw))


# ── the output read as data ─────────────────────────────────────────────────

class ParseDirective(unittest.TestCase):

    def test_ok(self):
        got = _ok()
        self.assertEqual(got['state'], f.FETCH_OK)
        self.assertEqual(got['epic'], EPIC)
        self.assertTrue(got['present'])
        self.assertEqual(got['fields'], {'branch': 'epic/e-1',
                                         'merge_policy': 'manual',
                                         'uat_policy': 'per-ticket'})
        self.assertEqual(got['extra'], {'base': 'develop',
                                        'sync_policy': 'none',
                                        'schema_version': '1'})
        self.assertEqual(got['sha256'],
                         f.directive_hash(True, got['fields']))

    def test_only_the_three_fields_are_hashed(self):
        # D8: Base, Sync Policy and Schema-Version are kept, not hashed.
        self.assertEqual(_ok()['sha256'],
                         _ok(base='main', sync='rebase-on-base-change',
                             schema='2')['sha256'])
        for kw in ({'branch': 'epic/e-2'}, {'merge': 'on-all-children-done'},
                   {'uat': 'epic'}):
            with self.subTest(kw=kw):
                self.assertNotEqual(_ok()['sha256'], _ok(**kw)['sha256'])

    def test_absent_is_the_defaults(self):
        got = f.parse_directive(_out('absent'))
        self.assertEqual(got['state'], f.FETCH_ABSENT)
        self.assertEqual(got['epic'], EPIC)
        self.assertFalse(got['present'])
        self.assertEqual(got['fields']['uat_policy'], f.UAT_POLICY_DEFAULT)
        self.assertNotEqual(got['sha256'], _ok()['sha256'])

    def test_other_states(self):
        self.assertEqual(f.parse_directive(_out('no-parent')),
                         {'state': f.FETCH_NO_PARENT, 'epic': ''})
        # Slice 6b-B1: a malformed answer carries the block's hash ('' from
        # a script that prints none).
        self.assertEqual(f.parse_directive(_out('malformed')),
                         {'state': f.FETCH_MALFORMED, 'epic': EPIC,
                          'fetch_hash': ''})
        self.assertEqual(f.parse_directive(_out('failed')),
                         {'state': f.FETCH_FAILED, 'epic': ''})

    def test_a_value_that_breaks_its_rule_is_malformed(self):
        for kw in ({'branch': 'Epic/Upper'}, {'branch': 'epic/../x'},
                   {'branch': 'epic/x/'}, {'branch': ''},
                   {'merge': 'auto'}, {'uat': 'never'}, {'base': 'a..b'},
                   {'sync': 'force'}, {'schema': 'v1'}):
            with self.subTest(kw=kw):
                self.assertEqual(_ok(**kw)['state'], f.FETCH_MALFORMED)

    def test_text_that_does_not_read_is_failed(self):
        for text in ('', 'garbage', 'DIRECTIVE_FETCH=maybe\n',
                     _out().replace(EPIC, 'E 1'),
                     _out('absent', epic=''), None, 12,
                     'x' * 9000):
            with self.subTest(text=str(text)[:40]):
                self.assertEqual(f.parse_directive(text)['state'],
                                 f.FETCH_FAILED)

    def test_unknown_names_and_later_lines_change_nothing(self):
        # The first line of a name wins; other names are ignored; a value
        # with a space does not match the line rule at all.
        text = (_out() + 'DIRECTIVE_BRANCH=epic/evil\nPATH=/x\n'
                'DIRECTIVE_MERGE_POLICY=on-all-children-done\n')
        self.assertEqual(f.parse_directive(text)['fields'],
                         _ok()['fields'])
        spaced = _out().replace('DIRECTIVE_BRANCH=epic/e-1',
                                'DIRECTIVE_BRANCH=epic/e 1')
        self.assertEqual(f.parse_directive(spaced)['state'],
                         f.FETCH_MALFORMED)

    def test_the_check_interval_setting(self):
        self.assertEqual(f.directive_check_secs({}), 300)
        self.assertEqual(f.directive_check_secs(
            {'FLEET_DIRECTIVE_CHECK_SECS': '600'}), 600)
        self.assertEqual(f.directive_check_secs(
            {'FLEET_DIRECTIVE_CHECK_SECS': '5'}), f.DIRECTIVE_CHECK_MIN)
        self.assertEqual(f.directive_check_secs(
            {'FLEET_DIRECTIVE_CHECK_SECS': '999999'}), 86400)
        # '²' is a digit to `str.isdigit` and not to `int` (review 6A-2).
        for bad in ('', 'x', '-1', '1.5', '\u00b2', '\u0663\u0660'):
            with self.subTest(bad=bad):
                self.assertEqual(f.directive_check_secs(
                    {'FLEET_DIRECTIVE_CHECK_SECS': bad}), 300)


class ReadThroughTheHelperRow(unittest.TestCase):
    """`read_directive` runs the pipeline's `directive-fetch.sh` as an
    argument list through the `directive-fetch` helper row (tracker group);
    the output is parsed, never sourced."""

    def setUp(self):
        self.lib = Path(self.enterContext(_tmpdir()))
        (self.lib / f.DIRECTIVE_SCRIPT).write_text('#!/bin/sh\n')
        self.enterContext(mock.patch.object(helper, 'script_lib_dir',
                                            return_value=self.lib))

    def test_the_call(self):
        done = subprocess.CompletedProcess([], 0, _out(), '')
        with mock.patch.object(helper, 'run_helper',
                               return_value=done) as run:
            got = f.read_directive(TID, timeout=7)
        self.assertEqual(got, _ok())
        (helper_id, argv), options = run.call_args
        self.assertEqual(helper_id, f.DIRECTIVE_HELPER)
        self.assertEqual(argv, ['bash', str(self.lib / f.DIRECTIVE_SCRIPT),
                                TID])
        self.assertEqual(options['timeout'], 7)
        self.assertNotIn('shell', options)
        row = helper.read_table()[f.DIRECTIVE_HELPER]
        self.assertEqual(row['zone'], 'control')
        self.assertEqual(row['groups'], 'tracker')

    def test_failures_read_as_none(self):
        for proc in (subprocess.CompletedProcess([], 2, '', 'usage'),
                     subprocess.CompletedProcess([], 1, _out(), '')):
            with self.subTest(proc=proc), mock.patch.object(
                    helper, 'run_helper', return_value=proc):
                self.assertIsNone(f.read_directive(TID))
        for exc in (subprocess.TimeoutExpired('bash', 30), OSError('x')):
            with self.subTest(exc=exc), mock.patch.object(
                    helper, 'run_helper', side_effect=exc):
                self.assertIsNone(f.read_directive(TID))

    def test_a_bad_ticket_or_no_script_starts_nothing(self):
        with mock.patch.object(helper, 'run_helper') as run:
            self.assertIsNone(f.read_directive('-x'))
            self.assertIsNone(f.read_directive('A;B'))
            self.assertIsNone(f.read_directive(None))
            (self.lib / f.DIRECTIVE_SCRIPT).unlink()
            self.assertIsNone(f.read_directive(TID))
        run.assert_not_called()


def _tmpdir():
    import tempfile
    return tempfile.TemporaryDirectory(prefix='facts-directive-')


# ── what fleetd records ─────────────────────────────────────────────────────

class Recording(unittest.TestCase):

    def _dispatch(self, env, rec, tid=TID, gen=1):
        rec.first_dispatch(tid, gen, env.obs([], whole=True))
        rec.drain_once()

    def test_f6_a_failed_first_fetch_is_unverified_and_holds_nothing(self):
        env = _DirEnv(self, _Tracker({TID: None}))
        rec = env.recorder()
        self._dispatch(env, rec)
        self.assertEqual(env.tracker.calls, [TID])
        got = env.facts_file()
        self.assertEqual(got['CONTROL_DIRECTIVE_STATE'], f.DIRECTIVE_UNVERIFIED)
        self.assertEqual(got['CONTROL_MERGE_POLICY'], '')
        self.assertEqual(got['CONTROL_INTEGRATION_BRANCH'], '')
        self.assertEqual(env.directive_notes(), [])
        self.assertEqual(env.link_notes(), [])
        self.assertEqual(env.notices, [])
        self.assertEqual(rec.health()['directive_failed'], 1)
        # The next good fetch is the first sight.
        env.tracker.answers[TID] = _ok()
        env.clock.now += 301
        rec.reaped(TID, 'STEP_1', 2, env.obs([], step='STEP_1'))
        rec.drain_once()
        self.assertEqual(len(env.directive_notes()), 1)
        self.assertEqual(env.directive_notes()[0]['source'],
                         f.DIRECTIVE_FIRST)

    def test_a_malformed_first_fetch_is_unverified_too(self):
        env = _DirEnv(self, _Tracker({TID: f.parse_directive(
            _out('malformed'))}))
        rec = env.recorder()
        self._dispatch(env, rec)
        self.assertEqual(env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_UNVERIFIED)
        self.assertEqual(env.directive_notes(), [])
        self.assertEqual(rec.health()['directive_malformed'], 1)

    def test_first_sight_records_the_epic_and_the_link(self):
        env = _DirEnv(self, _Tracker({TID: _ok(merge='on-all-children-done',
                                               uat='epic')}))
        rec = env.recorder()
        self._dispatch(env, rec)
        (note,) = env.directive_notes()
        self.assertEqual(note['epic'], EPIC)
        self.assertEqual(note['ticket'], TID)
        self.assertEqual(note['source'], f.DIRECTIVE_FIRST)
        self.assertNotIn('previous', note)
        self.assertEqual(note['fields'], {'branch': 'epic/e-1',
                                          'merge_policy':
                                              'on-all-children-done',
                                          'uat_policy': 'epic'})
        self.assertEqual(note['extra']['base'], 'develop')
        self.assertTrue(f.directive_ext_ok(note))
        (link,) = env.link_notes()
        self.assertEqual(link['value'], {'epic': EPIC})
        self.assertIsNone(link['from'])
        self.assertEqual(link['source'], 'first-sight')
        got = env.facts_file()
        # Slice 6b-B1: the first sight is compared with the epic manifest.
        # There is none here, so the fetch (a directive added) is looser:
        # the manifest's values (no directive) are effective, `verified`,
        # and the fetch waits for a person (test_facts_directive_hold.py).
        self.assertEqual(note['compared'], f.KIND_LOOSEN)
        self.assertEqual(got['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)
        self.assertEqual(got['CONTROL_MERGE_POLICY'], '')
        self.assertEqual(got['CONTROL_UAT_POLICY'], 'per-ticket')
        self.assertEqual(got['CONTROL_INTEGRATION_BRANCH'], '')
        self.assertEqual(rec.facts_of(TID)['directive'], {'epic': EPIC})
        self.assertEqual(env.notices, [])

    def test_an_absent_directive_is_recorded_and_reads_none(self):
        env = _DirEnv(self, _Tracker({TID: f.parse_directive(
            _out('absent'))}))
        rec = env.recorder()
        self._dispatch(env, rec)
        (note,) = env.directive_notes()
        self.assertFalse(note['present'])
        got = env.facts_file()
        # Slice 6b-B1: compared with no manifest: the same, `verified`
        # with no values (was `none` in 6a).
        self.assertEqual(note['compared'], f.KIND_SAME)
        self.assertEqual(got['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)
        self.assertEqual(got['CONTROL_MERGE_POLICY'], '')

    def test_no_parent_records_nothing(self):
        env = _DirEnv(self, _Tracker({TID: f.parse_directive(
            _out('no-parent'))}))
        rec = env.recorder()
        self._dispatch(env, rec)
        self.assertEqual(env.directive_notes(), [])
        self.assertEqual(env.link_notes(), [])
        self.assertEqual(env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_NONE)

    def test_one_epic_record_for_two_children(self):
        env = _DirEnv(self, _Tracker({TID: _ok(), OTHER: _ok()}))
        rec = env.recorder()
        self._dispatch(env, rec)
        self._dispatch(env, rec, OTHER)
        # D8: the first dispatch of each child always fetches.
        self.assertEqual(env.tracker.calls, [TID, OTHER])
        self.assertEqual(len(env.directive_notes()), 1)
        self.assertEqual(sorted(n['ticket'] for n in env.link_notes()),
                         [TID, OTHER])
        self.assertEqual(env.facts_file_of(OTHER)['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)

    def test_the_check_interval(self):
        env = _DirEnv(self, _Tracker({TID: _ok(), OTHER: _ok()}))
        rec = env.recorder()
        self._dispatch(env, rec)
        # A boundary inside the interval does not fetch.
        env.clock.now += 100
        rec.reaped(TID, 'STEP_1', 2, env.obs([], step='STEP_1'))
        rec.drain_once()
        self.assertEqual(env.tracker.calls, [TID])
        # The interval is per epic: another child's first dispatch fetches,
        # and resets it.
        env.clock.now += 150
        self._dispatch(env, rec, OTHER)
        self.assertEqual(env.tracker.calls, [TID, OTHER])
        env.clock.now += 100      # 350 s after the first, 100 after OTHER
        rec.reaped(TID, 'STEP_2', 3, env.obs([], step='STEP_2'))
        rec.drain_once()
        self.assertEqual(env.tracker.calls, [TID, OTHER])
        env.clock.now += 201
        rec.reaped(TID, 'STEP_3', 4, env.obs([], step='STEP_3'))
        rec.drain_once()
        self.assertEqual(env.tracker.calls, [TID, OTHER, TID])
        # The same answer: no note.
        self.assertEqual(len(env.directive_notes()), 1)

    def test_the_setting_moves_the_interval(self):
        with mock.patch.dict(os.environ,
                             {'FLEET_DIRECTIVE_CHECK_SECS': '60'}):
            env = _DirEnv(self, _Tracker({TID: _ok()}))
            rec = env.recorder()
        self._dispatch(env, rec)
        env.clock.now += 61
        rec.reaped(TID, 'STEP_1', 2, env.obs([], step='STEP_1'))
        rec.drain_once()
        self.assertEqual(env.tracker.calls, [TID, TID])

    def test_a_change_is_recorded_and_decides_nothing(self):
        env = _DirEnv(self, _Tracker({TID: [_ok(), _ok(
            merge='on-all-children-done', uat='epic')]}))
        rec = env.recorder()
        self._dispatch(env, rec)
        first = env.directive_notes()[0]['sha256']
        env.clock.now += 301
        rec.reaped(TID, 'STEP_1', 2, env.obs([], step='STEP_1'))
        rec.drain_once()
        notes = env.directive_notes()
        self.assertEqual([n['source'] for n in notes],
                         [f.DIRECTIVE_FIRST, f.DIRECTIVE_CHANGED])
        self.assertEqual(notes[1]['previous'], first)
        # Slice 6b-B1: no epic manifest, so the effective record is "no
        # directive" (the first sight was looser) and the change, looser
        # still, does not move it; the hold is the supervisor's step
        # (test_facts_directive_hold.py). One log line.
        got = env.facts_file()
        self.assertEqual(got['CONTROL_MERGE_POLICY'], '')
        self.assertEqual(got['CONTROL_UAT_POLICY'], 'per-ticket')
        self.assertEqual(env.notices, [])
        self.assertEqual(rec.health()['directive_changed'], 1)
        self.assertTrue(any('loosened' in line for line in env.lines))
        entry = rec.directive_of(EPIC)
        self.assertEqual(entry['first']['sha256'], first)
        self.assertEqual(entry['latest']['sha256'], notes[1]['sha256'])

    def test_a_rebuild_keeps_the_record_and_adds_no_note(self):
        env = _DirEnv(self, _Tracker({TID: [_ok(), _ok(uat='epic'),
                                            _ok(uat='epic')]}))
        rec = env.recorder()
        self._dispatch(env, rec)
        env.clock.now += 301
        rec.reaped(TID, 'STEP_1', 2, env.obs([], step='STEP_1'))
        rec.drain_once()
        rec.stop()
        # fleetd restarts: the index is rebuilt from the ledger, and the
        # start fetches (the check times are in memory only).
        again = env.recorder()
        again.start_tickets([(TID, 2, env.obs([]), 'STEP_2')])
        again.drain_once()
        self.assertEqual(env.tracker.calls, [TID, TID, TID])
        self.assertEqual(
            {k: again.directive_of(EPIC)[k] for k in ('first', 'latest')},
            {k: rec.directive_of(EPIC)[k] for k in ('first', 'latest')})
        self.assertEqual(again.facts_of(TID)['directive'], {'epic': EPIC})
        # The same fields as the latest record: no third note.
        self.assertEqual(len(env.directive_notes()), 2)
        self.assertEqual(len(env.link_notes()), 1)

    def test_a_bad_check_secs_never_stops_the_recorder(self):
        with mock.patch.dict(os.environ,
                             {'FLEET_DIRECTIVE_CHECK_SECS': '\u00b2'}):
            env = _DirEnv(self, _Tracker({TID: _ok()}))
            rec = env.recorder()
        self._dispatch(env, rec)
        # The recorder still ran: the link and the state are written
        # (slice 6b-B1: compared, `verified`).
        self.assertEqual(env.link_notes()[0]['value'], {'epic': EPIC})
        self.assertEqual(env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)

    def test_a_reparented_ticket_keeps_its_epic(self):
        # Review 6A-1 (revision 13, owner decision 3): once linked in an
        # epoch, a fetch that names another epic records nothing for it.
        env = _DirEnv(self, _Tracker({TID: [
            _ok(merge='manual', uat='per-ticket'),
            _ok(epic='E-9', branch='epic/evil', merge='on-all-children-done',
                uat='epic'),
            _ok(epic='E-9', branch='epic/evil', merge='on-all-children-done',
                uat='epic')]}))
        rec = env.recorder()
        self._dispatch(env, rec)
        before = env.facts_file()
        env.clock.now += 301
        rec.reaped(TID, 'STEP_1', 2, env.obs([], step='STEP_1'))
        rec.drain_once()
        self.assertEqual(env.tracker.calls, [TID, TID])
        self.assertEqual([n['epic'] for n in env.directive_notes()], [EPIC])
        self.assertEqual([n['value'] for n in env.link_notes()],
                         [{'epic': EPIC}])
        keys = ('CONTROL_DIRECTIVE_STATE', 'CONTROL_MERGE_POLICY',
                'CONTROL_UAT_POLICY', 'CONTROL_INTEGRATION_BRANCH')
        self.assertEqual({k: env.facts_file()[k] for k in keys},
                         {k: before[k] for k in keys})
        self.assertIsNone(rec.directive_of('E-9'))
        self.assertEqual(rec.health()['directive_parent_changed'], 1)
        # Once more in the epoch: counted again, logged once.
        env.clock.now += 301
        rec.reaped(TID, 'STEP_2', 3, env.obs([], step='STEP_2'))
        rec.drain_once()
        self.assertEqual(rec.health()['directive_parent_changed'], 2)
        self.assertEqual(len([ln for ln in env.lines
                              if 'keeps its epic' in ln]), 1)
        rec.stop()
        # A rebuild: still the first epic's link and values.
        again = env.recorder()
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['directive'], {'epic': EPIC})
        self.assertIsNone(again.directive_of('E-9'))
        # The kept record is still the first epic's (slice 6b-B1: compared
        # with no manifest, so the manifest's "no directive" is effective).
        self.assertEqual({k: env.facts_file()[k] for k in keys},
                         {k: before[k] for k in keys})
        self.assertEqual(before['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_VERIFIED)
        self.assertEqual(
            again.directive_of(EPIC)['first']['fields']['merge_policy'],
            'manual')
        self.assertEqual(
            again.directive_of(EPIC)['first']['fields']['uat_policy'],
            'per-ticket')

    def test_a_second_link_in_the_ledger_is_not_taken(self):
        # A link note from before the fix (source `boundary`) is skipped,
        # and a second first-sight link in the epoch does not move it.
        index = f.FactsIndex()
        base = {'ticket': TID, 'fact': f.FACT_DIRECTIVE, 'from': None,
                'source': 'first-sight', 'generation': 1, 'position': None,
                'epoch': 0, 'intent': '0' * 32}
        index.add({'kind': 'note', 'topic': f.TOPIC, 'seq': 1,
                   'ext': {**base, 'value': {'epic': EPIC}}})
        index.add({'kind': 'note', 'topic': f.TOPIC, 'seq': 2,
                   'ext': {**base, 'value': {'epic': 'E-9'},
                           'from': {'epic': EPIC}, 'source': 'boundary'}})
        index.add({'kind': 'note', 'topic': f.TOPIC, 'seq': 3,
                   'ext': {**base, 'value': {'epic': 'E-9'}}})
        self.assertEqual(index.ticket(TID).directive, {'epic': EPIC})

    def test_a_changed_note_with_no_first_record_is_no_first_record(self):
        changed = {'epic': EPIC, 'ticket': TID, 'generation': 1,
                   'present': True, 'fields': dict(_ok()['fields']),
                   'extra': dict(_ok()['extra']), 'sha256': _ok()['sha256'],
                   'source': f.DIRECTIVE_CHANGED, 'previous': 'a' * 64}
        index = f.FactsIndex()
        index.add({'kind': 'note', 'topic': f.TOPIC_DIRECTIVE, 'seq': 1,
                   'ext': changed})
        self.assertEqual(index.directives, {})

    def test_check_times_are_pruned_for_inactive_tickets(self):
        env = _DirEnv(self, _Tracker({TID: _ok()}))
        rec = env.recorder()
        self._dispatch(env, rec)
        self.assertIn(('ticket', TID), rec._directive_last)
        rec.terminal(TID, 1, 'done')
        rec.drain_once()
        self.assertEqual(rec._directive_last, {})

    def test_a_raising_pass_leaves_nothing_planned(self):
        env = _DirEnv(self, _Tracker({TID: _ok()}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([], whole=True))

        def boom(tasks, deadline=None):
            raise RuntimeError('x')
        with mock.patch.object(rec, '_do_fetches', boom), \
                self.assertRaises(RuntimeError):
            rec.drain_once()
        self.assertEqual(rec._directive_planned, set())

    def test_reads_and_fetches_share_one_budget(self):
        # Review 6A-6: the fetches get what the reads left, not a new 30 s.
        env = _DirEnv(self, _Tracker({TID: _ok()}))
        rec = env.recorder()
        seen = []

        def fetches(tasks, deadline=None):
            seen.append(deadline)
            return []
        rec.first_dispatch(TID, 1, env.obs([], whole=True))
        ticks = iter([100.0, 125.0, 125.0, 125.0])
        rec._read_tasks.append({'tid': TID})
        with mock.patch.object(rec, '_monotonic', lambda: next(ticks)), \
                mock.patch.object(rec, '_do_reads',
                                  lambda tasks, deadline=None: (
                                      seen.append(deadline) or [])), \
                mock.patch.object(rec, '_do_fetches', fetches):
            rec.drain_once()
        self.assertEqual(seen, [100.0 + f.PR_PASS_BUDGET_SECS] * 2)

    def test_a_note_of_the_wrong_shape_is_skipped(self):
        good = {'epic': EPIC, 'ticket': TID, 'generation': 1,
                'present': True, 'fields': dict(_ok()['fields']),
                'extra': dict(_ok()['extra']), 'sha256': _ok()['sha256'],
                'source': f.DIRECTIVE_FIRST, 'intent': '0' * 32}
        self.assertTrue(f.directive_ext_ok(good))
        for bad in ({'sha256': '0' * 64},
                    {'source': 'baseline'},
                    {'source': f.DIRECTIVE_CHANGED},          # no previous
                    {'previous': 'a' * 64},                   # first + prev
                    {'fields': {'branch': 'x y', 'merge_policy': 'manual',
                                'uat_policy': 'per-ticket'}},
                    {'present': False},
                    {'extra': {'base': 'a..b'}},
                    {'epic': 'E 1'}, {'x': 1}):
            with self.subTest(bad=bad):
                self.assertFalse(f.directive_ext_ok({**good, **bad}))
        index = f.FactsIndex()
        before = index.skipped
        index.add({'kind': 'note', 'topic': f.TOPIC_DIRECTIVE, 'seq': 3,
                   'ext': {**good, 'sha256': '0' * 64}})
        index.add({'kind': 'note', 'topic': f.TOPIC_DIRECTIVE, 'seq': 4,
                   'ext': {**good, 'source': f.DIRECTIVE_CHANGED}})
        self.assertEqual(index.directives, {})
        self.assertEqual(index.skipped, before + 2)

    def test_the_link_fact_shape(self):
        ext = {'ticket': TID, 'fact': f.FACT_DIRECTIVE,
               'value': {'epic': EPIC}, 'from': None, 'source': 'first-sight',
               'generation': 1, 'position': None, 'epoch': 0,
               'intent': '0' * 32}
        self.assertTrue(f.fact_ext_ok(ext))
        for bad in ({'value': {'epic': 'E 1'}}, {'value': 'E-1'},
                    {'value': {'epic': EPIC, 'x': 1}},
                    {'source': 'baseline'}, {'source': 'boundary'},
                    {'from': {'epic': ''}}):
            with self.subTest(bad=bad):
                self.assertFalse(f.fact_ext_ok({**ext, **bad}))

    def test_no_fetcher_fetches_nothing(self):
        env = _DirEnv(self, _Tracker({TID: _ok()}))
        rec = env.recorder(fetch=False)
        self._dispatch(env, rec)
        self.assertEqual(env.tracker.calls, [])
        self.assertEqual(env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_NONE)
        self.assertIsNone(rec.directive_before_merge(TID))

    def test_a_fetch_that_raises_is_a_failed_fetch(self):
        def boom(tid, timeout):
            raise RuntimeError('tracker crashed')
        env = _DirEnv(self, boom)
        rec = env.recorder()
        self._dispatch(env, rec)
        self.assertEqual(env.facts_file()['CONTROL_DIRECTIVE_STATE'],
                         f.DIRECTIVE_UNVERIFIED)


class BeforeTheMerge(unittest.TestCase):
    """D8: the directive is always fetched before fleetd's merge step."""

    def test_the_recorder_fetches_now_and_records(self):
        env = _DirEnv(self, _Tracker({TID: [None, _ok()]}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([], whole=True))
        rec.drain_once()
        self.assertEqual(env.directive_notes(), [])
        # Past the interval the merge fetches now.
        env.clock.now += 301
        self.assertEqual(rec.directive_before_merge(TID),
                         f.DIRECTIVE_VERIFIED)
        self.assertEqual(env.tracker.calls, [TID, TID])
        rec.drain_once()
        self.assertEqual(len(env.directive_notes()), 1)
        self.assertEqual(env.link_notes()[0]['value'], {'epic': EPIC})

    def test_a_recent_check_is_not_fetched_again(self):
        # Review 6A-3: a failed fetch, then two merge attempts within the
        # interval: one fetch call in all; `force` fetches all the same.
        env = _DirEnv(self, _Tracker({TID: [None, None, _ok()]}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([], whole=True))
        rec.drain_once()
        for _ in range(2):
            env.clock.now += 100
            self.assertEqual(rec.directive_before_merge(TID),
                             f.DIRECTIVE_UNVERIFIED)
        self.assertEqual(env.tracker.calls, [TID])
        self.assertEqual(rec.directive_before_merge(TID, force=True),
                         f.DIRECTIVE_UNVERIFIED)
        self.assertEqual(env.tracker.calls, [TID, TID])
        ctx = {'tid': TID, 'control_facts': rec}
        orchestration.directive_before_merge(ctx, 30)
        self.assertEqual(env.tracker.calls, [TID, TID])
        orchestration.directive_before_merge(ctx, 30, force=True)
        self.assertEqual(env.tracker.calls, [TID, TID, TID])

    def test_the_same_answer_does_not_rewrite_the_facts_file(self):
        # D7: the facts file is written after a change only.
        env = _DirEnv(self, _Tracker({TID: [_ok(), _ok()]}))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs([], whole=True))
        rec.drain_once()
        rev = env.facts_file()['CONTROL_FACTS_REV']
        self.assertEqual(rec.directive_before_merge(TID),
                         f.DIRECTIVE_VERIFIED)
        self.assertEqual(env.facts_file()['CONTROL_FACTS_REV'], rev)

    def test_nothing_before_the_ledger_was_read_or_for_another_ticket(self):
        env = _DirEnv(self, _Tracker({TID: _ok()}))
        rec = env.recorder()
        self.assertIsNone(rec.directive_before_merge(TID))
        rec.first_dispatch(TID, 1, env.obs([], whole=True))
        rec.drain_once()
        self.assertIsNone(rec.directive_before_merge(OTHER))
        self.assertEqual(env.tracker.calls, [TID])

    def test_the_merge_step_asks_before_it_reads_its_inputs(self):
        order = []

        class _Recorder:
            def faulted_unread(self):
                return False

            def directive_before_merge(self, tid, timeout):
                order.append(('directive', tid, timeout))
                return f.DIRECTIVE_UNVERIFIED

        def gather(ctx, lib_dir=None):
            order.append(('gather',))
            raise _Stop

        ctx = {'tid': TID, 'control_facts': _Recorder()}
        with mock.patch.object(orchestration, 'gather_merge_inputs',
                               gather), self.assertRaises(_Stop):
            orchestration.run_auto_merge({}, ctx, timeout=120)
        self.assertEqual(order, [('directive', TID, 30), ('gather',)])

    def test_flag_off_or_an_old_recorder_asks_nothing(self):
        self.assertIsNone(orchestration.directive_before_merge({'tid': TID}))
        self.assertIsNone(orchestration.directive_before_merge(
            {'tid': TID, 'control_facts': object()}))

        class _Raises:
            def faulted_unread(self):
                return False

            def directive_before_merge(self, tid, timeout):
                raise RuntimeError('x')
        self.assertIsNone(orchestration.directive_before_merge(
            {'tid': TID, 'control_facts': _Raises()}))


TID_SUP = 'TST-1'   # the cycle-trace harness's ticket


class _Stop(Exception):
    pass


class Supervisor(unittest.TestCase):
    """fleetd's own recorder fetches at the first dispatch with the flag on
    and never with it off."""

    def _run(self, flag):
        from fleetd.tests import _cycle_trace as ct
        from fleetd.tests.test_facts_supervisor import FactsHarness, _run
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=flag) as h:
            _run(h, script)
            return list(h.directive_reads)

    def test_flag_on_fetches(self):
        self.assertIn(TID_SUP, self._run(True))

    def test_flag_off_fetches_nothing(self):
        self.assertEqual(self._run(False), [])


if __name__ == '__main__':
    unittest.main()
