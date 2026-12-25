"""The control hold (control-recorded-facts D6, slice 4c-A): edge-triggered
keys, the flood budget, the key set cap, the pause and its bound, the mode
rule, the state file, deferred jobs and the health payload.

Run: python3 -m pytest fleet-controller/fleetd/tests/test_control_hold.py -v

No sleeping: every call takes the test's clock.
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

from fleetd import control_hold as ch  # noqa: E402

TID = 'WIL-7'
T0 = 1_800_000_000.0
FORGED = 'GATE|gate|done|auto-approved (complex + auto, policy, open_human=0)'


def _line(ts, body=FORGED):
    return f'{ts}|{body}\n'


class _Base(unittest.TestCase):

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix='control-hold-')
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.path = os.path.join(self.dir, 'control-holds.json')
        self.clock = T0
        self.holds = self.make()

    def make(self, pause=300):
        return ch.ControlHolds(self.dir, now=lambda: self.clock,
                               pause=pause, path=self.path)

    def gate(self, n, step='STEP_4'):
        """The evidence of a distinct forged gate line number n."""
        return ch.evidence_gate(_line('2026-01-01T00:00:00Z',
                                      'GATE|gate|done|x'), f'{step}_{n}')

    def pr(self, n):
        return ch.evidence_pr('org/repo', n, f'evil-{n}')


class Evidence(_Base):

    def test_f8b_same_line_ten_timestamps_is_one_key(self):
        statuses = []
        for i in range(10):
            ev = ch.evidence_gate(_line(f'2026-12-13T00:00:{i:02d}Z'),
                                  'STEP_4_5')
            statuses.append(self.holds.record(TID, ch.GATE_LINE_FORGED,
                                              ev)['status'])
        self.assertEqual(statuses, [ch.NEW] + [ch.KNOWN] * 9)

    def test_gate_evidence_ignores_message_and_whitespace(self):
        a = ch.evidence_gate('t1|GATE|gate|done|plan abc', 'STEP_4')
        b = ch.evidence_gate('t2|GATE |  gate|done|plan def\n', ' STEP_4 ')
        self.assertEqual(a, b)
        self.assertEqual(a, ('GATE', 'gate', 'done', 'STEP_4'))

    def test_line_fields_drops_timestamp_and_collapses(self):
        self.assertEqual(ch.line_fields('ts|META|autonomy|info|semi   auto'),
                         ('META', 'autonomy', 'info', 'semi auto'))
        self.assertEqual(ch.line_fields('no pipes  here'), ('no pipes here',))

    def test_mode_class_pr_evidence(self):
        self.assertEqual(ch.evidence_mode(' Auto '), ('auto',))
        self.assertEqual(ch.evidence_class('Simple\n'), ('simple',))
        self.assertEqual(ch.evidence_pr('o/r', 12, 'b'), ('o/r', '12', 'b'))

    def test_key_is_sha256_hex_and_code_scoped(self):
        key = ch.key_of(('auto',))
        self.assertRegex(key, r'^[0-9a-f]{64}$')
        a = self.holds.record(TID, ch.MODE_LOOSENED, ('x',))
        b = self.holds.record(TID, ch.CLASS_LOOSENED, ('x',), mode='manual')
        self.assertEqual(a['key'], b['key'])
        self.assertEqual((a['status'], b['status']), (ch.NEW, ch.NEW))

    def test_invalid_ticket_or_code(self):
        self.assertEqual(self.holds.record('../x', ch.PR_UNKNOWN, ('a',))
                         ['status'], ch.INVALID)
        self.assertEqual(self.holds.record(TID, 'NOPE', ('a',))['status'],
                         ch.INVALID)
        self.assertFalse(self.holds.is_held(TID))


class Budget(_Base):

    def test_f8c_six_keys_five_pauses_then_count(self):
        results = []
        for n in range(6):
            self.clock = T0 + n * 60
            results.append(self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n)))
        self.assertEqual([r['status'] for r in results],
                         [ch.NEW] * 5 + [ch.COUNTED])
        self.assertEqual([r['paused'] for r in results], [True] * 5 + [False])
        self.assertTrue(all(r['note'] and r['notice'] for r in results[:5]))
        self.assertIsNone(results[5]['note'])
        self.assertIsNone(results[5]['notice'])
        # The counted key did not restart the pause: the end is the fifth
        # key's start plus the pause, within the 2x bound.
        self.assertEqual(self.holds.pause_end(TID), T0 + 4 * 60 + 300)
        out = self.holds.run_pass()
        self.assertEqual(len(out['summaries']), 1)
        tid, note = out['summaries'][0]
        self.assertEqual((tid, note['code'], note['count']),
                         (TID, ch.PR_UNKNOWN, 1))
        self.assertEqual(note['keys'], [results[5]['key']])
        self.assertEqual(len(out['notices']), 1)

    def test_budget_is_per_code(self):
        for n in range(5):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        r = self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(0))
        self.assertEqual(r['status'], ch.NEW)

    def test_budget_frees_after_an_hour(self):
        for n in range(5):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        self.clock = T0 + ch.WINDOW_SECS
        self.assertEqual(self.holds.record(TID, ch.PR_UNKNOWN,
                                           self.pr(99))['status'], ch.NEW)

    def test_f8d_capped_key_not_new_after_the_hour(self):
        for n in range(6):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        self.clock = T0 + 2 * ch.WINDOW_SECS
        self.assertEqual(self.holds.record(TID, ch.PR_UNKNOWN,
                                           self.pr(5))['status'], ch.KNOWN)

    def test_one_summary_per_code_per_hour(self):
        for n in range(8):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        first = self.holds.run_pass()
        self.assertEqual(first['summaries'][0][1]['count'], 3)
        self.holds.record(TID, ch.PR_UNKNOWN, self.pr(50))
        self.clock = T0 + 600
        second = self.holds.run_pass()
        self.assertEqual(second['summaries'], [])
        self.assertEqual(second['notices'], [])
        self.clock = T0 + ch.WINDOW_SECS
        third = self.holds.run_pass()
        self.assertEqual([s[1]['count'] for s in third['summaries']], [1])
        self.assertEqual(len(third['notices']), 1)

    def test_one_notice_per_ticket_per_hour_across_codes(self):
        for n in range(6):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
            self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(n))
        out = self.holds.run_pass()
        self.assertEqual(len(out['summaries']), 2)
        self.assertEqual(len(out['notices']), 1)
        self.assertIn('GATE_LINE_FORGED 1', out['notices'][0][1])
        self.assertIn('PR_UNKNOWN 1', out['notices'][0][1])

    def test_summary_holds_at_most_100_hashes(self):
        holds = self.holds
        for n in range(5 + ch.SUMMARY_HASHES_MAX + 20):
            holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        note = holds.run_pass()['summaries'][0][1]
        self.assertEqual(note['count'], ch.SUMMARY_HASHES_MAX + 20)
        self.assertEqual(len(note['keys']), ch.SUMMARY_HASHES_MAX)
        self.assertLess(len(json.dumps(note)), 16 * 1024)


class KeySet(_Base):

    def test_500_keys_then_refused_and_counted(self):
        for n in range(ch.KEYS_MAX):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        r = self.holds.record(TID, ch.PR_UNKNOWN, self.pr(10_000))
        self.assertEqual(r['status'], ch.REFUSED)
        # The oldest key is still kept: never evicted.
        self.assertEqual(self.holds.record(TID, ch.PR_UNKNOWN,
                                           self.pr(0))['status'], ch.KNOWN)
        # A refused key stays refused (not remembered, counted again).
        self.assertEqual(self.holds.record(TID, ch.PR_UNKNOWN,
                                           self.pr(10_000))['status'],
                         ch.REFUSED)
        self.assertEqual(self.holds.health()['refused'], 2)
        self.assertEqual(self.holds.health()['keys'], ch.KEYS_MAX)

    def test_the_cap_is_per_code(self):
        # Review of #1004: a flood of PR_UNKNOWN pairs fills its own set
        # and does not silence a later mode or class find.
        for n in range(ch.KEYS_MAX):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        self.assertEqual(self.holds.record(TID, ch.PR_UNKNOWN,
                                           self.pr(9_999))['status'],
                         ch.REFUSED)
        r = self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertIn(r['status'], (ch.NEW, ch.COUNTED))
        self.assertTrue(self.holds.known(TID, ch.MODE_LOOSENED, r['key']))
        # And the per-code sets survive a reload.
        again = self.make()
        self.assertEqual(again.health()['keys'], ch.KEYS_MAX + 1)
        self.assertEqual(again.record(TID, ch.MODE_LOOSENED,
                                      ('auto',))['status'], ch.KNOWN)


class Pause(_Base):

    def test_clears_at_first_pass_after_pause(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertTrue(self.holds.is_held(TID))
        self.clock = T0 + 299
        self.assertEqual(self.holds.run_pass()['released'], [])
        self.assertTrue(self.holds.is_held(TID))
        self.clock = T0 + 300
        self.assertEqual(self.holds.run_pass()['released'], [TID])
        self.assertFalse(self.holds.is_held(TID))

    def test_past_end_still_held_until_pass(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 10_000
        self.assertTrue(self.holds.is_held(TID))

    def test_new_key_restarts_timer(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 200
        self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(1))
        self.assertEqual(self.holds.pause_end(TID), T0 + 500)
        self.clock = T0 + 400
        self.assertEqual(self.holds.run_pass()['released'], [])
        self.clock = T0 + 500
        self.assertEqual(self.holds.run_pass()['released'], [TID])

    def test_never_past_twice_the_pause(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        for n, at in enumerate((250, 500, 550)):
            self.clock = T0 + at
            self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(n))
        self.assertEqual(self.holds.pause_end(TID), T0 + 600)
        self.clock = T0 + 599
        self.assertEqual(self.holds.run_pass()['released'], [])
        self.clock = T0 + 600
        self.assertEqual(self.holds.run_pass()['released'], [TID])

    def test_known_key_does_not_restart(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 200
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertEqual(self.holds.pause_end(TID), T0 + 300)

    def test_new_pause_after_release_starts_fresh(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 300
        self.holds.run_pass()
        self.clock = T0 + 1000
        self.holds.record(TID, ch.MODE_LOOSENED, ('semi-auto',))
        self.assertEqual(self.holds.pause_end(TID), T0 + 1300)

    def test_new_key_after_an_ended_pause_starts_fresh(self):
        # No pass ran between the pause's end and the new key (a blocked
        # loop, fleetd down): the ended pause is gone, the new key starts
        # one of its own, and the next pass does not release the ticket.
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 700
        out = self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(1))
        self.assertTrue(out['paused'])
        self.assertEqual(self.holds.pause_end(TID), T0 + 1000)
        self.assertEqual(self.holds.run_pass()['released'], [])
        self.clock = T0 + 1000
        self.assertEqual(self.holds.run_pass()['released'], [TID])

    def test_new_key_at_the_exact_end_starts_fresh(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 300
        self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(1))
        self.assertEqual(self.holds.pause_end(TID), T0 + 600)
        # The bound counts from the fresh start, not from the ended one.
        self.clock = T0 + 550
        self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(2))
        self.assertEqual(self.holds.pause_end(TID), T0 + 850)

    def test_pause_setting(self):
        self.assertEqual(ch.pause_secs({}), 300)
        self.assertEqual(ch.pause_secs({ch.PAUSE_SETTING: ''}), 300)
        self.assertEqual(ch.pause_secs({ch.PAUSE_SETTING: ' 60 '}), 60)
        with mock.patch('sys.stderr'):
            for bad in ('0', '-5', 'abc', '1.5', str(ch.PAUSE_MAX + 1),
                        '9' * 40):
                self.assertEqual(ch.pause_secs({ch.PAUSE_SETTING: bad}), 300,
                                 bad)
        with mock.patch.dict(os.environ, {ch.PAUSE_SETTING: '42'}):
            holds = ch.ControlHolds(self.dir, path=self.path)
        self.assertEqual(holds.pause, 42)


class ModeRule(_Base):

    def test_pause_applies(self):
        for mode in ('auto', 'semi-auto', 'manual', None):
            for code in (ch.MODE_LOOSENED, ch.GATE_LINE_FORGED,
                         ch.PR_UNKNOWN):
                self.assertTrue(ch.pause_applies(code, mode), (code, mode))
        self.assertFalse(ch.pause_applies(ch.CLASS_LOOSENED, 'auto'))
        self.assertTrue(ch.pause_applies(ch.CLASS_LOOSENED, 'semi-auto'))
        self.assertTrue(ch.pause_applies(ch.CLASS_LOOSENED, 'manual'))
        # An unknown mode counts as the strictest.
        self.assertTrue(ch.pause_applies(ch.CLASS_LOOSENED, None))
        self.assertFalse(ch.pause_applies('NOPE', 'manual'))

    def test_class_in_auto_notes_without_pause(self):
        r = self.holds.record(TID, ch.CLASS_LOOSENED,
                              ch.evidence_class('simple'), mode='auto')
        self.assertEqual(r['status'], ch.NEW)
        self.assertFalse(r['paused'])
        self.assertIsNotNone(r['note'])
        self.assertIn('no pause', r['notice'])
        self.assertFalse(self.holds.is_held(TID))

    def test_class_in_semi_auto_pauses(self):
        r = self.holds.record(TID, ch.CLASS_LOOSENED,
                              ch.evidence_class('simple'), mode='semi-auto')
        self.assertTrue(r['paused'])
        self.assertTrue(self.holds.is_held(TID))


class PersonCode(_Base):

    def test_person_code_waits_for_release(self):
        self.holds.record(TID, 'DIRECTIVE_CHANGED', ('x',))
        self.assertIsNone(self.holds.pause_end(TID))
        self.clock = T0 + 10 * 3600
        self.assertEqual(self.holds.run_pass()['released'], [])
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertFalse(self.holds.is_held(TID))


class Person(_Base):
    """Slice 6b-A: `DIRECTIVE_CHANGED` is a person code (plan-6b 6b-A)."""

    def ev(self, n=1, episode=10):
        return ch.evidence_directive('E-1', episode, f'{n:064x}')

    def test_directive_changed_is_a_person_code(self):
        self.assertIn(ch.DIRECTIVE_CHANGED, ch.CODES)
        self.assertIn(ch.DIRECTIVE_CHANGED, ch.PERSON_CODES)
        self.assertEqual(ch.evidence_directive('E-1', 10, 'A' * 64),
                         ('E-1', '10', 'a' * 64))

    def test_person_codes_skip_the_budget(self):
        # A timed code past the budget is COUNTED and does not pause; a
        # person code is never counted, has no note and no notice of its
        # own (the caller sends one per epic and episode), and pauses.
        for n in range(ch.BUDGET + 3):
            out = self.holds.record(f'WIL-{n}', ch.DIRECTIVE_CHANGED,
                                    self.ev(n))
            self.assertEqual(out['status'], ch.NEW)
            self.assertTrue(out['paused'])
            self.assertIsNone(out['note'])
            self.assertIsNone(out['notice'])
        for n in range(ch.BUDGET + 3):
            out = self.holds.record(TID, ch.DIRECTIVE_CHANGED,
                                    self.ev(n, episode=n))
            self.assertEqual(out['status'], ch.NEW, n)
            self.assertTrue(self.holds.is_held(TID))
        self.assertEqual(self.holds._tickets[TID]['counted'], 0)
        self.assertEqual(self.holds.run_pass()['summaries'], [])

    def test_a_refused_person_key_still_pauses(self):
        row = self.holds._tickets.setdefault(TID, ch._new_ticket())
        row['keys'] += [f'{ch.DIRECTIVE_CHANGED}:{n:064x}'
                        for n in range(ch.KEYS_MAX)]
        out = self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev(9999))
        self.assertEqual(out['status'], ch.REFUSED)
        self.assertTrue(out['paused'])
        self.assertTrue(self.holds.is_held(TID))
        self.assertEqual(self.holds.pause_code(TID), ch.DIRECTIVE_CHANGED)

    def test_a_known_person_key_makes_a_lost_pause_again(self):
        # Level-triggered: a pause a lost or edited file dropped comes back
        # at the next record of the same key.
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.holds._tickets[TID]['pause'] = None
        out = self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.assertEqual(out['status'], ch.KNOWN)
        self.assertTrue(out['paused'])
        self.assertTrue(self.make().is_held(TID))

    def test_a_timed_key_keeps_the_person_pause(self):
        first = self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.clock = T0 + 10
        out = self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertEqual(out['status'], ch.NEW)
        self.assertIsNotNone(out['notice'])
        pause = self.holds._tickets[TID]['pause']
        self.assertEqual((pause['code'], pause['key'], pause['person']),
                         (ch.DIRECTIVE_CHANGED, first['key'], True))
        self.assertIsNone(self.holds.pause_end(TID))
        self.clock = T0 + 10 * 3600
        self.assertEqual(self.holds.run_pass()['released'], [])
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertFalse(self.holds.is_held(TID))

    def test_a_person_key_during_a_timed_pause_takes_it_over(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.assertEqual(self.holds.pause_code(TID), ch.DIRECTIVE_CHANGED)
        self.assertIsNone(self.holds.pause_end(TID))

    def test_release_ends_only_a_person_pause_of_that_code(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertFalse(self.holds.release(TID, ch.MODE_LOOSENED))
        self.assertFalse(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertTrue(self.holds.is_held(TID))
        self.assertFalse(self.holds.release('WIL-404', ch.DIRECTIVE_CHANGED))
        self.holds.record('WIL-8', ch.DIRECTIVE_CHANGED, self.ev())
        self.assertFalse(self.holds.release('WIL-8', 'OTHER_CODE'))
        self.assertTrue(self.holds.release('WIL-8', ch.DIRECTIVE_CHANGED))
        self.assertFalse(self.holds.release('WIL-8', ch.DIRECTIVE_CHANGED))

    def test_a_person_pause_loads_as_a_person_pause(self):
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        again = self.make()
        self.assertTrue(again.is_held(TID))
        self.assertIsNone(again.pause_end(TID))
        self.assertEqual(again.health()['held'][0]['person'], True)

    # Review of 6b-B1.

    def test_b1_s1_release_falls_back_to_an_absorbed_timed_pause(self):
        # A timed pause the person pause took over still holds after the
        # person's release while its end is to come, and only then.
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        end = self.holds.pause_end(TID)
        self.clock = T0 + 10
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        # Kept across a load too.
        self.holds = self.make()
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertTrue(self.holds.is_held(TID))
        self.assertEqual(self.holds.pause_code(TID), ch.MODE_LOOSENED)
        self.assertEqual(self.holds.pause_end(TID), end)
        self.clock = end
        self.assertEqual(self.holds.run_pass()['released'], [TID])
        self.assertFalse(self.holds.is_held(TID))

    def test_b1_s1_an_absorbed_pause_past_its_end_is_gone(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.clock = T0 + 10 * 3600
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertFalse(self.holds.is_held(TID))

    def test_b1_m2_a_person_pause_keeps_its_epic(self):
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.assertEqual(self.holds.pause_ref(TID), 'E-1')
        self.assertEqual(self.make().pause_ref(TID), 'E-1')
        self.holds.record(TID, ch.DIRECTIVE_CHANGED,
                          ch.evidence_directive('E-2', 11, 'b' * 64))
        self.assertEqual(self.make().pause_ref(TID), 'E-2')
        self.holds.record('WIL-8', ch.MODE_LOOSENED, ('auto',))
        self.assertEqual(self.holds.pause_ref('WIL-8'), '')
        # Not a ticket's shape: kept as none.
        self.holds.record('WIL-9', ch.DIRECTIVE_CHANGED, ('../x', '1', 'a'))
        self.assertTrue(self.holds.is_held('WIL-9'))
        self.assertEqual(self.holds.pause_ref('WIL-9'), '')

    # Whole-PR review of #1014.

    def test_pr_s3_a_timed_pause_during_a_person_pause_outlives_it(self):
        # The reviewer's probe: a timed key arriving while a person pause
        # holds the ticket is kept under it; the release falls back to it
        # (across a load too) until its own end.
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.clock = T0 + 10
        out = self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertTrue(out['paused'])
        self.assertEqual(self.holds.pause_code(TID), ch.DIRECTIVE_CHANGED)
        self.holds = self.make()
        self.clock = T0 + 20
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertTrue(self.holds.is_held(TID))
        self.assertEqual(self.holds.pause_code(TID), ch.MODE_LOOSENED)
        self.assertEqual(self.holds.pause_end(TID), T0 + 10 + 300)
        self.clock = T0 + 310
        self.assertEqual(self.holds.run_pass()['released'], [TID])
        self.assertFalse(self.holds.is_held(TID))

    def test_pr_s3_a_second_timed_key_restarts_the_kept_pause(self):
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.clock = T0 + 10
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 200
        self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(1))
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertEqual(self.holds.pause_code(TID), ch.GATE_LINE_FORGED)
        self.assertEqual(self.holds.pause_end(TID), T0 + 200 + 300)
        # Its first start stays: PAUSE_BOUND counts from it.
        self.assertEqual(self.holds._tickets[TID]['pause']['since'], T0 + 10)

    def test_pr_s3_a_kept_pause_past_its_end_is_gone_at_release(self):
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 301
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertFalse(self.holds.is_held(TID))

    def test_fu_s1_a_timed_key_after_the_kept_pause_ended_starts_anew(self):
        # Follow-up FU-S1 (the reviewer's probe, run A): a long person
        # pause, timed K1, then after K1's pause would have ended (> 2P) a
        # timed K2. K2 starts a fresh kept pause, not a restart of K1's
        # (whose PAUSE_BOUND, counted from K1, has passed), so the release
        # holds the ticket until K2 + P; a load agrees.
        self.holds.record(TID, ch.DIRECTIVE_CHANGED, self.ev())
        self.clock = T0 + 10
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 10 + ch.PAUSE_BOUND * 300 + 600
        k2 = self.clock
        self.assertEqual(self.holds.run_pass()['released'], [])
        out = self.holds.record(TID, ch.GATE_LINE_FORGED, self.gate(1))
        self.assertTrue(out['paused'])
        self.clock = k2 + 10
        self.assertTrue(self.holds.release(TID, ch.DIRECTIVE_CHANGED))
        self.assertTrue(self.holds.is_held(TID))
        self.assertEqual(self.holds.pause_code(TID), ch.GATE_LINE_FORGED)
        self.assertEqual(self.holds.pause_end(TID), k2 + 300)
        self.assertEqual(self.holds._tickets[TID]['pause']['since'], k2)
        self.holds.save()
        loaded = self.make()
        self.assertTrue(loaded.is_held(TID))
        self.assertEqual(loaded.pause_end(TID), k2 + 300)
        self.clock = k2 + 299
        self.assertEqual(loaded.run_pass()['released'], [])
        self.clock = k2 + 300
        self.assertEqual(loaded.run_pass()['released'], [TID])

    def test_n2_the_ticket_id_rule_is_the_recorders(self):
        from fleetd import facts
        for tid in ('WIL-7', 'A.1', 'a_b-c.d', 'X' * 64, 'X' * 65, '.A',
                    '-A', 'A-1\n', 'A 1', 'A/1', ''):
            ok = (len(tid) <= ch.TID_MAX
                  and bool(ch._TID_RE.match(tid)))
            self.assertEqual(ok, bool(facts._TICKET.match(tid)), repr(tid))
        self.assertTrue(self.holds.record('A.1', ch.DIRECTIVE_CHANGED,
                                          self.ev())['paused'])
        self.assertEqual(self.holds.record('A-1\n', ch.DIRECTIVE_CHANGED,
                                           self.ev())['status'], ch.INVALID)
        self.assertTrue(self.make().is_held('A.1'))


class PersonFlagOnLoad(_Base):

    def test_a_stored_person_flag_of_a_timed_code_is_not_kept(self):
        # Review of #1004, A5: nothing calls `release` for a timed code, so
        # a stored `person: true` would hold the ticket for ever.
        data = {'v': 1, 'tickets': {TID: {'keys': [], 'pause': {
            'code': ch.MODE_LOOSENED, 'key': 'a' * 64, 'since': T0,
            'started': T0, 'person': True}}}}
        with open(self.path, 'w') as f:
            json.dump(data, f)
        holds = self.make()
        self.assertTrue(holds.is_held(TID))
        self.assertEqual(holds.pause_end(TID), T0 + 300)
        self.clock = T0 + 300
        self.assertEqual(holds.run_pass()['released'], [TID])

    def test_a_person_code_is_a_person_pause_whatever_the_file_says(self):
        with mock.patch.object(ch, 'PERSON_CODES', ('DIRECTIVE_CHANGED',)):
            data = {'v': 1, 'tickets': {TID: {'keys': [], 'pause': {
                'code': 'DIRECTIVE_CHANGED', 'key': 'a' * 64, 'since': T0,
                'started': T0, 'person': False}}}}
            with open(self.path, 'w') as f:
                json.dump(data, f)
            self.assertIsNone(self.make().pause_end(TID))


class BaseNotice(_Base):

    def test_a_base_mismatch_has_its_own_sentence(self):
        r = self.holds.record(TID, ch.PR_UNKNOWN, self.pr(1),
                              detail=ch.DETAIL_BASE)
        self.assertIn('base is neither branch', r['notice'])
        self.assertNotIn('head is not', r['notice'])
        r = self.holds.record(TID, ch.PR_UNKNOWN, self.pr(2))
        self.assertIn('head is not a branch', r['notice'])


class StateFile(_Base):

    def test_persists_across_a_reload(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        for n in range(6):
            self.holds.record(TID, ch.PR_UNKNOWN, self.pr(n))
        # A key past the budget is written at the next pass's save (one
        # write a cycle, review of #1004 round 2); the pause was at once.
        self.holds.save()
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o600)
        again = self.make()
        self.assertTrue(again.is_held(TID))
        self.assertEqual(again.pause_end(TID), self.holds.pause_end(TID))
        self.assertEqual(again.record(TID, ch.MODE_LOOSENED,
                                      ('auto',))['status'], ch.KNOWN)
        # The budget window and the pending summary survive too.
        self.assertEqual(again.record(TID, ch.PR_UNKNOWN,
                                      self.pr(77))['status'], ch.COUNTED)
        self.assertEqual(again.run_pass()['summaries'][0][1]['count'], 2)
        self.assertEqual(again.health()['state_file'], 'ok')

    def test_nothing_recorded_writes_no_file(self):
        self.holds.run_pass()
        self.assertFalse(os.path.exists(self.path))

    def test_default_path_is_control_root(self):
        env = {k: v for k, v in os.environ.items()
               if k != 'FLEET_CONTROL_STATE_DIR'}
        with mock.patch.dict(os.environ, env, clear=True):
            path = ch.state_path(self.dir)
        self.assertEqual(Path(path), Path(self.dir) / 'control-holds.json')

    def _corrupt(self, data):
        with open(self.path, 'wb') as f:
            f.write(data)
        with mock.patch('sys.stderr') as err:
            ch._said.clear()
            holds = self.make()
        return holds, err

    def test_corrupt_file_starts_empty(self):
        holds, err = self._corrupt(b'{not json')
        self.assertEqual(holds.health()['tickets'], 0)
        self.assertNotEqual(holds.health()['state_file'], 'ok')
        self.assertTrue(err.write.called)
        # And it is usable: a new key is recorded and written.
        self.assertEqual(holds.record(TID, ch.PR_UNKNOWN, self.pr(1))
                         ['status'], ch.NEW)
        self.assertTrue(self.make().is_held(TID))

    def test_wrong_shape_starts_empty(self):
        holds, _ = self._corrupt(json.dumps({'v': 99, 'tickets': {}})
                                 .encode())
        self.assertEqual(holds.health()['state_file'], 'wrong-shape')

    def test_oversized_file_starts_empty(self):
        holds, _ = self._corrupt(b' ' * (ch.STATE_LIMIT + 10) + b'{}')
        self.assertEqual(holds.health()['tickets'], 0)
        self.assertNotEqual(holds.health()['state_file'], 'ok')

    def test_link_is_not_followed(self):
        target = os.path.join(self.dir, 'elsewhere.json')
        with open(target, 'w') as f:
            json.dump({'v': 1, 'tickets': {TID: {'keys': [], 'pause': {
                'code': ch.PR_UNKNOWN, 'key': 'a' * 64, 'since': T0,
                'started': T0, 'person': False}}}}, f)
        os.symlink(target, self.path)
        with mock.patch('sys.stderr'):
            holds = self.make()
        self.assertFalse(holds.is_held(TID))

    def test_bad_entries_are_skipped(self):
        good = 'PR_UNKNOWN:' + 'b' * 64
        data = {'v': 1, 'tickets': {
            TID: {'keys': [good, 'PR_UNKNOWN:short', 'NOPE:' + 'c' * 64, 7],
                  'pause': {'code': ch.PR_UNKNOWN, 'key': 'a' * 64,
                            'since': T0 + 9999, 'started': T0 + 9999}},
            '../bad': {'keys': []}}}
        holds, _ = self._corrupt(json.dumps(data).encode())
        self.assertEqual(holds.health()['keys'], 1)
        self.assertFalse(holds.is_held(TID))   # a time in the future
        self.assertEqual(holds.health()['tickets'], 1)

    def test_fit_drops_idle_tickets_first(self):
        with mock.patch.object(ch, 'STATE_LIMIT', 4000):
            self.holds.record('HELD-1', ch.MODE_LOOSENED, ('auto',))
            for i in range(10):
                self.clock = T0 + i
                self.holds.record(f'IDLE-{i}', ch.CLASS_LOOSENED, ('s',),
                                  mode='auto')
            self.holds.save()
            with open(self.path) as f:
                self.assertLessEqual(len(f.read()), 4001)
            self.assertTrue(self.make().is_held('HELD-1'))

    def _plant(self, n):
        tickets = {f'T{i}': {} for i in range(n)}
        tickets['HELD-1'] = {'keys': [], 'touched': 1, 'pause': {
            'code': ch.PR_UNKNOWN, 'key': 'a' * 64, 'since': T0,
            'started': T0, 'person': False}}
        with open(self.path, 'w') as f:
            json.dump({'v': 1, 'tickets': tickets}, f)

    def test_a1_a_planted_file_of_many_tickets_is_capped_at_load(self):
        # Review of #1004, A1: ~650k `{}` tickets under the size limit made
        # the load and every write take hours. At most TICKETS_MAX are
        # read, paused ones first; the rest are counted.
        self._plant(ch.TICKETS_MAX * 5)
        ch._said.clear()
        with mock.patch('sys.stderr') as err:
            holds = self.make()
        self.assertEqual(len(holds._tickets), ch.TICKETS_MAX)
        self.assertEqual(holds.tickets_refused, ch.TICKETS_MAX * 4 + 1)
        self.assertEqual(holds.health()['tickets_refused'],
                         ch.TICKETS_MAX * 4 + 1)
        self.assertTrue(holds.is_held('HELD-1'))
        self.assertEqual(sum('left out' in str(c) for c in
                             err.write.call_args_list), 1)
        # The next write leaves the planted rest out of the file.
        self.assertTrue(holds.save())
        with open(self.path) as f:
            self.assertEqual(len(json.load(f)['tickets']), ch.TICKETS_MAX)

    def test_a1_fit_dumps_the_whole_state_a_bounded_number_of_times(self):
        # The old `_fit` re-dumped the whole state once per dropped ticket
        # (quadratic). Now: one dump to measure, one per ticket of its own
        # row, one to confirm.
        self._plant(ch.TICKETS_MAX - 1)
        holds = self.make()
        whole = []
        real = json.dumps

        def counting(obj, *a, **kw):
            if isinstance(obj, dict) and 'tickets' in obj:
                whole.append(1)
            return real(obj, *a, **kw)
        holds._dirty = True
        with mock.patch.object(ch, 'STATE_LIMIT', 2000), \
                mock.patch.object(ch.json, 'dumps', counting), \
                mock.patch('sys.stderr') as err:
            holds.save()
        self.assertLessEqual(len(whole), 2)
        self.assertIn('HELD-1', holds._tickets)
        self.assertLess(len(holds._tickets), 20)
        with open(self.path) as f:
            self.assertLessEqual(len(f.read()), 2001)
        self.assertEqual(sum('idle ticket' in str(c) for c in
                             err.write.call_args_list), 1)

    def test_the_file_is_written_only_when_the_state_changed(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        with mock.patch.object(ch.worker_file, 'write_atomic_path') as w:
            self.clock = T0 + 10
            self.holds.run_pass()
            self.holds.save()
            self.assertFalse(w.called)
            self.clock = T0 + 400
            self.assertEqual(self.holds.run_pass()['released'], [TID])
            self.assertTrue(w.called)


class ReviewRound2(_Base):
    """Review of #1004, round 2: R2-3 (never write a file the next load
    refuses), the load ranking, spawn rows, the dirty flag and one write
    a cycle."""

    def _paused(self, n, keys_per_code):
        """`n` paused tickets with `keys_per_code` stored keys of every
        code (what `record` accumulates under a flood)."""
        for t in range(n):
            tid = f'WIL-{t}'
            self.holds.record(tid, ch.PR_UNKNOWN,
                              ch.evidence_pr('o/r', t, 'h'), mode='auto')
            row = self.holds._tickets[tid]
            row['keys'] += [f'{c}:{(t * 10_000 + ci * 1_000 + j):064x}'
                            for ci, c in enumerate(ch.CODES)
                            for j in range(keys_per_code)]
        self.holds._dirty = True

    def test_r2_3_paused_tickets_over_the_limit_keep_every_pause(self):
        # adv4.py: 60 paused tickets x 4 codes x 500 keys gave a 9.9 MB
        # file that the next load refused as too large: every pause and
        # every put-off job lost. Scaled down with a smaller limit.
        with mock.patch.object(ch, 'STATE_LIMIT', 200_000), \
                mock.patch('sys.stderr'):
            self._paused(8, 500)
            self.holds.save_deferred({'WIL-0': ('reconcile',)})
            self.assertLessEqual(os.path.getsize(self.path), 200_000)
            again = self.make()
            self.assertEqual(again.state_refused, '')
            for t in range(8):
                tid = f'WIL-{t}'
                self.assertTrue(again.is_held(tid), tid)
                pause = again._tickets[tid]['pause']
                self.assertIn(f"{pause['code']}:{pause['key']}",
                              again._tickets[tid]['keys'])
            self.assertEqual(again.load_deferred(lambda t: True)[0],
                             {'WIL-0': ('reconcile',)})
        self.assertGreater(self.holds.keys_trimmed, 0)
        self.assertEqual(self.holds.health()['keys_trimmed'],
                         self.holds.keys_trimmed)

    def test_r2_3_a_state_that_cannot_fit_keeps_the_previous_file(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        with open(self.path) as f:
            before = f.read()
        ch._said.clear()
        with mock.patch.object(ch, 'STATE_LIMIT', 300), \
                mock.patch('sys.stderr'):
            for t in range(10):
                self.holds.record(f'WIL-{t}', ch.MODE_LOOSENED, ('auto',))
            self.assertFalse(self.holds.save())
        with open(self.path) as f:
            self.assertEqual(f.read(), before)
        self.assertGreaterEqual(self.holds.write_refused, 1)
        self.assertTrue(self.make().is_held(TID))

    def test_junk_pause_rows_do_not_push_a_real_pause_out(self):
        tickets = {f'J{i}': {'pause': {}, 'touched': T0}
                   for i in range(ch.TICKETS_MAX + 10)}
        tickets['HELD-1'] = {'keys': [], 'touched': 1, 'pause': {
            'code': ch.PR_UNKNOWN, 'key': 'a' * 64, 'since': T0 - 10,
            'started': T0 - 10}}
        with open(self.path, 'w') as f:
            json.dump({'v': 1, 'tickets': tickets}, f)
        with mock.patch('sys.stderr'):
            self.assertTrue(self.make().is_held('HELD-1'))

    def test_a_touched_in_the_future_does_not_rank_first(self):
        tickets = {f'F{i}': {'touched': T0 + 10 ** 6}
                   for i in range(ch.TICKETS_MAX)}
        tickets['RECENT'] = {'keys': [], 'touched': T0 - 5}
        with open(self.path, 'w') as f:
            json.dump({'v': 1, 'tickets': tickets}, f)
        with mock.patch('sys.stderr'):
            holds = self.make()
        self.assertIn('RECENT', holds._tickets)

    def test_known_marks_the_state_changed(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertTrue(self.holds.save())
        self.clock = T0 + 50
        self.assertEqual(self.holds.record(TID, ch.MODE_LOOSENED,
                                           ('auto',))['status'], ch.KNOWN)
        self.assertTrue(self.holds._dirty)
        self.holds.save()
        self.assertEqual(self.make()._tickets[TID]['touched'], T0 + 50)

    def test_one_write_a_cycle_and_at_once_for_a_new_pause(self):
        with mock.patch.object(ch.worker_file, 'write_atomic_path',
                               wraps=ch.worker_file.write_atomic_path) as w:
            # Not paused (the class code in auto): written at the pass.
            self.holds.record(TID, ch.CLASS_LOOSENED, ('s',), mode='auto')
            self.holds.note_spawn(TID, 1, 4, step='STEP_4')
            self.assertEqual(w.call_count, 0)
            self.holds.run_pass()
            self.assertEqual(w.call_count, 1)
            # A new pause: at once.
            self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
            self.assertEqual(w.call_count, 2)

    def test_spawn_rows_carry_the_step_and_go_at_the_end(self):
        self.holds.note_spawn(TID, 3, 40, step='STEP_4', index=0)
        self.assertEqual(self.holds.spawn_offset(TID, 3), 40)
        self.assertEqual(self.holds.spawn_offset(TID, 3, step='STEP_4'), 40)
        self.assertIsNone(self.holds.spawn_offset(TID, 3, step='STEP_4_5'))
        self.assertIsNone(self.holds.spawn_offset(TID, 3, step='STEP_4',
                                                  index=1))
        self.assertIsNone(self.holds.spawn_offset(TID, 2))
        self.holds.save()
        self.assertEqual(self.make().spawn_offset(TID, 3, step='STEP_4'), 40)
        self.holds.forget_spawn(TID)
        self.assertIsNone(self.holds.spawn_offset(TID, 3))
        self.holds.save()
        self.assertIsNone(self.make().spawn_offset(TID, 3))

    def test_spawn_rows_are_ranked_by_time(self):
        with mock.patch.object(ch, 'TICKETS_MAX', 3):
            for i, tid in enumerate(('Z-1', 'A-1', 'M-1', 'B-1')):
                self.holds.note_spawn(tid, 1, 1, now=T0 + i)
            # The oldest spawn (Z-1) went, not the first by name.
            self.assertEqual(sorted(self.holds._spawns),
                             ['A-1', 'B-1', 'M-1'])
            self.holds.save()
            data = json.loads(Path(self.path).read_text())
            data['spawns']['Y-1'] = dict(data['spawns']['A-1'], at=T0 - 99)
            Path(self.path).write_text(json.dumps(data))
            self.assertEqual(sorted(self.make()._spawns),
                             ['A-1', 'B-1', 'M-1'])


class Deferred(_Base):

    def known(self, tid):
        return tid in (TID, 'WIL-8')

    def exit_record(self, tid, generation):
        return {'tid': tid, 'generation': generation, 'exit_code': 0,
                'exit_type': 'exit', 'action': 'deferred'}

    def test_round_trip_through_a_reload(self):
        jobs = {TID: ('reap', {'generation': 3, 'path': '/x'}, 0, 'exit'),
                'WIL-8': ('reconcile',)}
        self.assertTrue(self.holds.save_deferred(jobs))
        with open(self.path) as f:
            self.assertNotIn('/x', f.read())
        again = self.make()
        got, dropped = again.load_deferred(self.known, self.exit_record)
        self.assertEqual(got, {TID: ('replay', 3, 0, 'exit'),
                               'WIL-8': ('reconcile',)})
        self.assertEqual(dropped, [])

    def test_unknown_ticket_and_no_exit_record_are_dropped(self):
        self.holds.save_deferred({'X-1': ('reconcile',),
                                  TID: ('replay', 3, 0, 'exit')})
        got, dropped = self.make().load_deferred(self.known, lambda t, g:
                                                 None)
        self.assertEqual(got, {})
        self.assertEqual(sorted(dropped), ['generation', 'unknown-ticket'])

    def test_no_known_keeps_nothing(self):
        self.holds.save_deferred({TID: ('reconcile',)})
        self.assertEqual(self.make().load_deferred()[0], {})

    def test_empty_set_clears(self):
        self.holds.save_deferred({TID: ('reconcile',)})
        self.holds.save_deferred({})
        self.assertEqual(self.make().load_deferred(self.known)[0], {})

    def test_deferred_kept_while_holds_change(self):
        self.holds.save_deferred({TID: ('reconcile',)})
        again = self.make()
        again.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.assertEqual(self.make().load_deferred(self.known)[0],
                         {TID: ('reconcile',)})


class Health(_Base):

    def test_shape(self):
        self.holds.record(TID, ch.MODE_LOOSENED, ('auto',))
        self.clock = T0 + 100
        h = self.holds.health()
        self.assertEqual(set(h), {'held', 'tickets', 'keys', 'counted',
                                  'refused', 'tickets_refused',
                                  'keys_trimmed', 'write_refused',
                                  'pause_secs', 'state_file'})
        self.assertEqual(h['tickets'], 1)
        self.assertEqual(h['pause_secs'], 300)
        row = h['held'][0]
        self.assertEqual(set(row), {'tid', 'code', 'key', 'person', 'since',
                                    'until', 'remaining_secs'})
        self.assertEqual((row['tid'], row['code'], len(row['key']),
                          row['remaining_secs']),
                         (TID, ch.MODE_LOOSENED, 12, 200))
        json.dumps(h)

    def test_notice_has_no_log_text(self):
        r = self.holds.record(TID, ch.GATE_LINE_FORGED,
                              ch.evidence_gate('t|GATE|gate|done|secret',
                                               'STEP_9'))
        self.assertNotIn('secret', r['notice'])
        self.assertIn(r['key'][:12], r['notice'])
        self.assertEqual(r['note']['evidence'],
                         ['GATE', 'gate', 'done', 'STEP_9'])


if __name__ == '__main__':
    unittest.main()


class ReviewRound3(_Base):
    """Review of #1004, round 3: `_fit` sizes a stored key with its
    separator and measures the state before it drops a spawn position."""

    def test_trimming_keys_that_is_enough_keeps_the_spawn_rows(self):
        self.holds.record(TID, ch.PR_UNKNOWN, ch.evidence_pr('o/r', 1, 'h'),
                          mode='auto')
        row = self.holds._tickets[TID]
        row['keys'] += [f'{ch.MODE_LOOSENED}:{j:064x}' for j in range(2000)]
        for t in range(20):
            self.holds.note_spawn(f'WIL-{t}', 1, 10, step='STEP_4',
                                  now=T0)
        self.holds._dirty = True
        full = len(json.dumps(self.holds._payload(), sort_keys=True))
        own = f"{row['pause']['code']}:{row['pause']['key']}"
        bare = dict(row, keys=[own])
        self.holds._tickets[TID] = bare
        without = len(json.dumps(self.holds._payload(), sort_keys=True))
        self.holds._tickets[TID] = row
        # Too large by 99 % of what the stored keys take: trimming keys
        # alone is enough.
        limit = without + (full - without) // 100 + 1
        with mock.patch.object(ch, 'STATE_LIMIT', limit + 1), \
                mock.patch('sys.stderr'):
            self.assertTrue(self.holds.save())
        self.assertLessEqual(os.path.getsize(self.path), limit + 1)
        self.assertEqual(len(self.holds._spawns), 20)
        self.assertEqual(self.holds.write_refused, 0)
        again = self.make()
        self.assertTrue(again.is_held(TID))
        self.assertIn(own, again._tickets[TID]['keys'])
