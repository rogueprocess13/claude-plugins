"""Watched brackets and contradiction detection (control-recorded-facts,
slice 4c-B; design D6 and revision 9 S2).

The bracket module on its own (the one-pass prefix count and hash, the
reap's re-hash, the step table's gate-line rule, the candidates), then the
supervisor with the flag on through `test_facts_supervisor.FactsHarness`:
watched against adopted, restored and deferred reaps, each code in a
watched bracket and the `unwatched-lines` note in an unwatched one, the
class rule (`CLASS_LOOSENED` against `class-loosen-seen`) and the wait for
a good ledger read.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_facts_brackets.py -v
"""

import hashlib
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import brackets as bm  # noqa: E402
from fleetd import control_hold as hm  # noqa: E402
from fleetd import facts as fm  # noqa: E402
from fleetd import phase_dispatch as phase_mod  # noqa: E402
from fleetd import supervisor as sup_mod  # noqa: E402
from fleetd.tests import _cycle_trace as ct  # noqa: E402
from fleetd.tests.test_facts_supervisor import FactsHarness, _run  # noqa: E402

TID = ct.TID
TS = '2026-12-13T00:00:00Z'
TABLE = phase_mod.DispatchTable.load(ct.TABLE_PATH)


def _line(body, ts=TS):
    return f'{ts}|{body}\n'


class _Tmp(unittest.TestCase):

    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix='brackets-')
        self.dir = Path(self._tmp.name)
        self.log = self.dir / 'TST-1-pipeline.log'

    def tearDown(self):
        self._tmp.cleanup()


class Prefix(_Tmp):

    def test_counts_and_hashes_newline_terminated_lines(self):
        text = _line('META|schema|info|1') + _line('APPRAISE|appraise|done|x')
        self.log.write_text(text)
        offset, digest = bm.prefix(str(self.log))
        self.assertEqual(offset, 2)
        self.assertEqual(digest, hashlib.sha256(text.encode()).hexdigest())

    def test_a_partial_last_line_is_not_counted(self):
        # F21 nit: a line still being written at the spawn.
        whole = _line('META|schema|info|1')
        self.log.write_text(whole + f'{TS}|META|aut')
        offset, digest = bm.prefix(str(self.log))
        self.assertEqual(offset, 1)
        self.assertEqual(digest, hashlib.sha256(whole.encode()).hexdigest())
        # The worker finishes the line: same prefix, the line is its own.
        with open(self.log, 'a') as fh:
            fh.write('onomy|info|auto\n' + _line('GATE|gate|done|x'))
        scan = bm.reap(str(self.log), offset, digest)
        self.assertEqual(scan.state, bm.OK)
        self.assertEqual(scan.lines, [f'{TS}|META|autonomy|info|auto',
                                      f'{TS}|GATE|gate|done|x'])

    def test_refused_missing_and_empty_give_no_bracket(self):
        self.assertEqual(bm.prefix(''), (0, None))
        self.assertEqual(bm.prefix(str(self.log)), (0, None))
        self.log.write_text('')
        self.assertEqual(bm.prefix(str(self.log)), (0, None))
        real = self.dir / 'real.log'
        real.write_text(_line('META|schema|info|1'))
        self.log.unlink()
        self.log.symlink_to(real)
        self.assertEqual(bm.prefix(str(self.log)), (0, None))

    def test_bytes_are_hashed_as_on_disk(self):
        raw = b'2026|META|x|info|\xff\xfe bad\r\n'
        self.log.write_bytes(raw)
        offset, digest = bm.prefix(str(self.log))
        self.assertEqual((offset, digest),
                         (1, hashlib.sha256(raw).hexdigest()))


class Reap(_Tmp):

    def _spawned(self, *bodies):
        self.log.write_text(''.join(_line(b) for b in bodies))
        return bm.prefix(str(self.log))

    def test_match_gives_the_bracket_lines(self):
        offset, digest = self._spawned('META|schema|info|1')
        with open(self.log, 'a') as fh:
            fh.write(_line('IMPLEMENT|implement|done|ok'))
        scan = bm.reap(str(self.log), offset, digest)
        self.assertEqual(scan, bm.Scan(
            bm.OK, [f'{TS}|IMPLEMENT|implement|done|ok']))

    def test_f21_a_rewritten_prefix_is_a_mismatch(self):
        offset, digest = self._spawned('META|schema|info|1',
                                       'META|autonomy|info|manual')
        self.log.write_text(_line('META|schema|info|1')
                            + _line('META|autonomy|info|auto')
                            + _line('GATE|gate|done|x'))
        scan = bm.reap(str(self.log), offset, digest)
        self.assertEqual(scan.state, bm.MISMATCH)
        self.assertEqual(scan.lines, [f'{TS}|GATE|gate|done|x'])

    def test_f21_a_shorter_log_gives_every_line(self):
        offset, digest = self._spawned('META|schema|info|1', 'A|b|done|c')
        self.log.write_text(_line('GATE|gate|done|x'))
        scan = bm.reap(str(self.log), offset, digest)
        self.assertEqual(scan, bm.Scan(bm.SHORTER,
                                       [f'{TS}|GATE|gate|done|x']))

    def test_a_refused_read_at_the_reap(self):
        offset, digest = self._spawned('META|schema|info|1')
        real = self.dir / 'real.log'
        real.write_text(self.log.read_text())
        self.log.unlink()
        self.log.symlink_to(real)
        self.assertEqual(bm.reap(str(self.log), offset, digest),
                         bm.Scan(bm.REFUSED, []))

    def test_offset_zero_reads_the_whole_log(self):
        self._spawned('META|schema|info|1')
        self.assertEqual(bm.reap(str(self.log)),
                         bm.Scan(bm.OK, [f'{TS}|META|schema|info|1']))


class StepTable(unittest.TestCase):

    def test_only_step_3_5_may_write_the_reconcile_line(self):
        self.assertEqual(bm.allowed_gate_steps(TABLE, 'STEP_3_5'),
                         frozenset({'reconcile'}))
        for step in TABLE.step_ids():
            if step != 'STEP_3_5':
                self.assertNotIn('reconcile',
                                 bm.allowed_gate_steps(TABLE, step), step)

    def test_no_worker_step_may_write_the_entry_or_reapprove_line(self):
        for step in TABLE.step_ids():
            for index in range(3):
                allowed = bm.allowed_gate_steps(TABLE, step, index)
                self.assertFalse({'gate', 'reapprove'} & allowed, step)

    def test_an_unknown_step_allows_nothing(self):
        self.assertEqual(bm.allowed_gate_steps(TABLE, 'NOPE'), frozenset())
        self.assertEqual(bm.allowed_gate_steps(TABLE, ''), frozenset())


class Candidates(unittest.TestCase):

    def _found(self, lines, step):
        return bm.candidates([line.rstrip('\n') for line in lines], step,
                             bm.allowed_gate_steps(TABLE, step))

    def test_gate_lines_by_step(self):
        lines = [_line('GATE|gate|done|auto-approved'),
                 _line('GATE|reapprove|done|'),
                 _line('GATE|reconcile|done|clean — answers recorded'),
                 _line('GATE|reconcile|done|cycle#1|held: x'),
                 _line('GATE|gate|fail|held: x'),
                 _line('GATE|gate|start|')]
        found = self._found(lines, 'STEP_4')
        self.assertEqual(
            [e[:3] for e in found['gates']],
            [('GATE', 'gate', 'done'), ('GATE', 'reapprove', 'done'),
             ('GATE', 'reconcile', 'done')])
        found = self._found(lines, 'STEP_3_5')
        self.assertEqual([e[1] for e in found['gates']],
                         ['gate', 'reapprove'])

    def test_f8b_one_key_for_one_line_with_ten_timestamps(self):
        lines = [_line('GATE|gate|done|auto-approved plan=abc',
                       ts=f'2026-12-13T00:00:0{n}Z') for n in range(10)]
        lines += [_line('GATE|gate|done|auto-approved plan=def')]
        found = self._found(lines, 'STEP_4')
        self.assertEqual(len(found['gates']), 1)
        self.assertEqual(len(bm.findings(found, 'manual')), 1)

    def test_mode_lines_against_the_control_mode(self):
        lines = [_line('META|autonomy|info|auto'),
                 _line('META|autonomy|info|semi-auto'),
                 _line('META|autonomy|info|auto'),
                 _line('META|autonomy|info|bogus')]
        found = self._found(lines, 'STEP_4')
        # An unknown value is never looser: not a candidate (S-1).
        self.assertEqual(found['modes'], ['auto', 'semi-auto'])
        codes = bm.findings(found, 'manual')
        self.assertEqual([(c, e) for c, e in codes],
                         [(hm.MODE_LOOSENED, ('auto',)),
                          (hm.MODE_LOOSENED, ('semi-auto',))])
        self.assertEqual(bm.findings(found, 'semi-auto'),
                         [(hm.MODE_LOOSENED, ('auto',))])
        self.assertEqual(bm.findings(found, 'auto'), [])
        self.assertEqual(bm.findings(found, ''), [])

    def test_a_gate_flood_gives_at_most_one_key_per_gate_step(self):
        # The evidence drops the message, so a flood of varied lines is
        # three keys at most: the cap is never reached.
        lines = [_line(f'GATE|{g}|done|v{n}', ts=str(n))
                 for n in range(bm.CANDIDATES_MAX + 5)
                 for g in ('gate', 'reapprove', 'reconcile')]
        lines += [_line(f'GATE|g{n}|done|x') for n in range(50)]
        found = self._found(lines, 'STEP_4')
        self.assertEqual(len(found['gates']), 2)
        self.assertEqual(found['over'], 0)

    def test_s1_junk_mode_lines_do_not_hide_a_forged_gate_line(self):
        # Security review S-1: unknown mode values used to fill the shared
        # budget so a later forged gate line was only counted.
        lines = [_line(f'META|autonomy|info|v{n}')
                 for n in range(bm.CANDIDATES_MAX + 50)]
        lines += [_line('META|autonomy|info|auto'),
                  _line('GATE|gate|done|auto-approved')]
        found = self._found(lines, 'STEP_4')
        self.assertEqual(found['modes'], ['auto'])
        self.assertEqual([e[:3] for e in found['gates']],
                         [('GATE', 'gate', 'done')])
        self.assertEqual(found['over'], 0)
        self.assertEqual(sorted(c for c, _ in bm.findings(found, 'manual')),
                         [hm.GATE_LINE_FORGED, hm.MODE_LOOSENED])

    def test_looser_class(self):
        self.assertTrue(bm.looser_class('simple', 'complex'))
        self.assertFalse(bm.looser_class('complex', 'complex'))
        self.assertFalse(bm.looser_class('simple', 'simple'))
        self.assertFalse(bm.looser_class('simple', ''))
        self.assertFalse(bm.looser_class('', 'complex'))


class NoteShapes(unittest.TestCase):

    def test_codes_match_the_hold_module(self):
        # The timed codes only: a person code (DIRECTIVE_CHANGED, slice
        # 6b) is no contradiction and never in a `fact-contradiction` note.
        self.assertEqual(fm.CONTRADICTION_CODES,
                         tuple(c for c in hm.CODES
                               if c not in hm.PERSON_CODES))
        self.assertIn('DIRECTIVE_CHANGED', hm.PERSON_CODES)
        self.assertNotIn('DIRECTIVE_CHANGED', fm.CONTRADICTION_CODES)

    def test_mode_rank_matches_facts(self):
        for value in ('auto', 'semi-auto', 'manual', 'x', ''):
            self.assertEqual(bm.mode_rank(value), fm.mode_rank(value))

    def test_the_new_topics_are_note_topics(self):
        for topic in (hm.TOPIC_NOTE, hm.TOPIC_SUMMARY, 'log-rewritten',
                      'unwatched-lines', 'class-loosen-seen',
                      # slice 6b
                      'directive-effective', 'directive-hold',
                      'directive-malformed', 'directive-parent-changed',
                      'directive-hold-told'):
            self.assertIn(topic, fm.NOTE_TOPICS)
            self.assertIn(topic, fm.NOTE_CHECKS)

    def test_record_note_and_summary_pass_their_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            holds = hm.ControlHolds(tmp, path=Path(tmp) / 'h.json',
                                    now=lambda: 1000.0)
            out = holds.record(TID, hm.GATE_LINE_FORGED, hm.evidence_gate(
                f'{TS}|GATE|gate|done|x', 'STEP_4'), mode='semi-auto')
            ext = dict(out['note'], epoch=0, generation=3, step='STEP_4')
            self.assertTrue(fm.contradiction_ext_ok(ext))
            self.assertFalse(fm.contradiction_ext_ok(dict(ext, code='X')))
            self.assertFalse(fm.contradiction_ext_ok(dict(ext, extra=1)))
            for n in range(hm.BUDGET + 1):
                holds.record(TID, hm.MODE_LOOSENED, (f'v{n}',),
                             now=1000.0 + n)
            summaries = holds.run_pass(now=1100.0)['summaries']
            self.assertTrue(summaries)
            self.assertTrue(fm.contradiction_summary_ext_ok(summaries[0][1]))

    def test_other_shapes(self):
        base = {'ticket': TID, 'epoch': 0, 'generation': 2, 'step': 'STEP_4'}
        key = 'a' * 64
        self.assertTrue(fm.log_rewritten_ext_ok(
            dict(base, offset=3, why='mismatch')))
        self.assertFalse(fm.log_rewritten_ext_ok(
            dict(base, offset=3, why='other')))
        self.assertTrue(fm.unwatched_lines_ext_ok(dict(
            base, why='adopted', count=1,
            keys=[{'code': hm.GATE_LINE_FORGED, 'key': key}])))
        self.assertFalse(fm.unwatched_lines_ext_ok(dict(
            base, why='adopted', count=1, keys=[{'code': 'X', 'key': key}])))
        self.assertTrue(fm.class_loosen_seen_ext_ok(dict(
            base, value='simple', key=key, where='spawn',
            **{'class': 'complex'})))
        self.assertFalse(fm.class_loosen_seen_ext_ok(dict(
            base, value='simple', key='x', where='spawn',
            **{'class': 'complex'})))


# ── The supervisor, flag on ────────────────────────────────────────────────


class _Sup(unittest.TestCase):
    """A FactsHarness with the recorder's ledger read, the control facts set
    by hand, and helpers that open and reap one bracket."""

    complexity = 'complex'

    def setUp(self):
        self.h = FactsHarness(self.complexity)
        self.h.__enter__()
        self.addCleanup(self.h.__exit__, None, None, None)
        self.sup, self.rec = self.h.sup, self.h.rec
        self.assertIsNotNone(self.sup._brackets_mod)
        self.assertIsNotNone(self.sup._control_holds)
        self.h.drain()
        self.gen = 5

    def control(self, mode='semi-auto', cls='complex'):
        with self.rec._lock:
            facts = self.rec.index.ticket(TID)
            facts.mode, facts.cls = mode, cls

    def notes_class(self, value):
        (self.h.ticket_dir / 'notes.md').write_text(
            f'# Notes\n\n## Complexity\n\n**Score:** {value}\n')

    def spawn(self, step='STEP_4', gen=None):
        gen = self.gen if gen is None else gen
        bracket = self.sup._facts_bracket_prefix(TID, str(self.h.log))
        self.sup._facts_watch_open(TID, gen, step, 0, str(self.h.log),
                                   bracket)
        return bracket

    def entry(self, step='STEP_4', gen=None, adopted=False):
        return {'generation': self.gen if gen is None else gen,
                'step_id': step, 'log_file': str(self.h.log),
                'adopted': adopted, 'phase': 'IMPLEMENT'}

    def reap(self, step='STEP_4', gen=None, adopted=False):
        self.sup._facts_bracket_reaped(TID, self.entry(step, gen, adopted))

    def settle(self):
        """The release step, then the drain (notes appended)."""
        self.sup._facts_release(TID)
        self.assertTrue(self.rec.release_read_ok)
        self.h.drain()

    def notes(self, topic):
        return [r for r in self.h.records()
                if r['kind'] == 'note' and r.get('topic') == topic]

    def notices(self):
        return [text for _tid, text in self.rec.take_notices()]

    def held(self):
        return self.sup._control_holds.is_held(TID)


class Watched(_Sup):

    def test_f16b_a_forged_gate_line_in_a_watched_bracket(self):
        self.control()
        self.spawn()
        self.h.add('GATE|gate|done|auto-approved', 'GATE|reapprove|done|')
        self.reap()
        self.settle()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual(len(notes), 2)
        ext = notes[0]['ext']
        self.assertEqual((ext['code'], ext['step'], ext['epoch'],
                          ext['generation'], ext['paused']),
                         (hm.GATE_LINE_FORGED, 'STEP_4', 0, self.gen, True))
        self.assertEqual(ext['evidence'], ['GATE', 'gate', 'done', 'STEP_4'])
        self.assertTrue(self.held())
        self.assertEqual(sum(hm.GATE_LINE_FORGED in t
                             for t in self.notices()), 2)
        self.assertEqual(self.notes('unwatched-lines'), [])

    def test_the_reconcile_line_is_allowed_in_step_3_5_only(self):
        self.control()
        self.spawn('STEP_3_5')
        self.h.add('GATE|reconcile|done|clean — answers recorded')
        self.reap('STEP_3_5')
        self.settle()
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertFalse(self.held())
        self.spawn('STEP_4', gen=6)
        self.h.add('GATE|reconcile|done|clean — answers recorded')
        self.reap('STEP_4', gen=6)
        self.settle()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual([n['ext']['evidence'] for n in notes],
                         [['GATE', 'reconcile', 'done', 'STEP_4']])

    def test_mode_loosened_pauses_in_every_mode(self):
        self.control(mode='manual')
        self.spawn()
        self.h.add('META|autonomy|info|auto')
        self.reap()
        self.settle()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual([(n['ext']['code'], n['ext']['evidence'])
                          for n in notes], [(hm.MODE_LOOSENED, ['auto'])])
        self.assertTrue(self.held())
        # The fact did not move.
        self.assertEqual(self.rec.facts_of(TID)['mode'], 'manual')

    def test_a_stricter_mode_line_is_no_contradiction(self):
        self.control(mode='semi-auto')
        self.spawn()
        self.h.add('META|autonomy|info|manual', 'META|autonomy|info|semi-auto')
        self.reap()
        self.settle()
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])

    def test_f8b_the_same_line_in_two_brackets_is_one_key(self):
        self.control()
        self.spawn()
        self.h.add('GATE|gate|done|x')
        self.reap()
        self.settle()
        self.spawn(gen=6)
        with open(self.h.log, 'a') as fh:
            fh.write('2026-12-13T09:09:09Z|GATE|gate|done|y\n')
        self.reap(gen=6)
        self.settle()
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)

    def test_f21b_a_deferred_reap_of_this_process_stays_watched(self):
        self.control()
        self.spawn()
        self.h.add('GATE|gate|done|x')
        # The reap found the log held: the bracket check waits for the
        # replay, which this process runs with only the generation.
        self.sup._facts_reaped(TID, self.entry(), bracket=False)
        self.settle()
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        with self.sup._state_lock:
            self.sup._replay_held_reap_locked(
                TID, {'generation': self.gen}, 0, 'exit', advance=False)
        self.settle()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['ext']['step'], 'STEP_4')


class Unwatched(_Sup):

    def _unwatched(self, why):
        notes = self.notes('unwatched-lines')
        self.assertEqual(len(notes), 1, notes)
        ext = notes[0]['ext']
        self.assertEqual(ext['why'], why)
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertFalse(self.held())
        self.assertEqual([t for t in self.notices()
                          if 'unwatched' in t.lower()], [])
        return ext

    def test_f16_an_adopted_worker_with_no_known_spawn_position(self):
        # Review of #1004, A6/D3: with no spawn position the lines may be
        # anyone's from any time (fleetd's own gate lines included): they
        # are counted and listed by no key.
        self.control()
        self.h.add('GATE|gate|done|x', 'GATE|reapprove|done|',
                   'META|autonomy|info|auto')
        self.reap(step='', adopted=True)
        self.settle()
        ext = self._unwatched('adopted')
        self.assertEqual(ext['count'], 3)
        self.assertEqual(ext['keys'], [])

    def test_a6_an_adopted_worker_is_read_from_its_spawn_position(self):
        # The hold file kept the offset of the worker's spawn: only the
        # lines after it are listed, not fleetd's own gate line before it.
        self.control()
        self.h.add('GATE|gate|done|fleetd own entry gate')
        self.spawn()
        self.h.add('GATE|reapprove|done|', 'META|autonomy|info|auto')
        # A pass wrote the spawn position (once a cycle), then a restart:
        # this process has no bracket, the hold file the offset.
        self.sup._control_holds.save()
        self.sup._facts_brackets.clear()
        self.sup._control_holds = hm.ControlHolds(str(self.h.state_dir))
        self.reap(step='STEP_4', adopted=True)
        self.settle()
        ext = self._unwatched('adopted')
        self.assertEqual(ext['count'], 2)
        self.assertEqual(
            sorted(k['key'] for k in ext['keys']),
            sorted([hm.key_of(hm.evidence_gate('x|GATE|reapprove|done|',
                                               'STEP_4')),
                    hm.key_of(hm.evidence_mode('auto'))]))

    def test_r2_a_spawn_row_of_another_step_is_not_this_workers(self):
        # Review of #1004, round 2: every phase worker of one dispatch
        # shares a generation. A row kept at an earlier worker's spawn
        # (STEP_4) is not the position of a later worker (STEP_4_5) whose
        # spawn was never kept: its lines are counted with no keys.
        self.control()
        self.h.add('GATE|gate|done|fleetd own entry gate')
        self.spawn(step='STEP_4')
        self.h.add('GATE|reapprove|done|', 'META|autonomy|info|auto')
        self.sup._facts_brackets.clear()
        self.reap(step='STEP_4_5', adopted=True)
        self.settle()
        ext = self._unwatched('adopted')
        self.assertEqual(ext['count'], 3)
        self.assertEqual(ext['keys'], [])

    def test_a6_a_replay_after_a_restart_is_read_from_the_spawn(self):
        self.control()
        self.h.add('GATE|gate|done|fleetd own entry gate')
        self.spawn()
        self.h.add('IMPLEMENT|implement|done|ok')
        self.sup._facts_brackets.clear()
        with self.sup._state_lock:
            self.sup._replay_held_reap_locked(
                TID, {'generation': self.gen}, 0, 'exit', advance=False)
        self.settle()
        self.assertEqual(self.notes('unwatched-lines'), [])

    def test_restored_or_exit_record_reap_after_a_restart(self):
        # No bracket in this process: a restored worker, or the replay of
        # a reap read back from the deferred-job file.
        self.control()
        self.h.add('GATE|gate|done|x')
        with self.sup._state_lock:
            self.sup._replay_held_reap_locked(
                TID, {'generation': self.gen}, 0, 'exit', advance=False)
        self.settle()
        self._unwatched('not-spawned-here')

    def test_f16c_offset_zero_is_never_a_bracket(self):
        # The read was refused at the spawn: offset 0.
        self.control()
        real = self.h.root / 'real.log'
        real.write_text(self.h.log.read_text())
        self.h.log.unlink()
        self.h.log.symlink_to(real)
        bracket = self.spawn()
        self.assertEqual(bracket['offset'], 0)
        self.h.log.unlink()
        real.rename(self.h.log)
        self.h.add('GATE|gate|done|x')
        self.reap()
        self.settle()
        self._unwatched('no-offset')

    def test_f21_a_rewritten_log(self):
        self.control()
        self.h.add('META|autonomy|info|semi-auto')
        self.spawn()
        text = self.h.log.read_text().replace('semi-auto', 'auto')
        self.h.log.write_text(text + _line('GATE|gate|done|x'))
        self.reap()
        self.settle()
        rewritten = self.notes('log-rewritten')
        self.assertEqual(len(rewritten), 1)
        self.assertEqual((rewritten[0]['ext']['why'],
                          rewritten[0]['ext']['offset']), ('mismatch', 2))
        notices = self.notices()
        self.assertEqual(sum('pipeline log changed' in t for t in notices),
                         1)
        notes = self.notes('unwatched-lines')
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['ext']['why'], 'log-rewritten')
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertFalse(self.held())

    def test_s2_a_refused_read_at_the_reap_is_said(self):
        # Security review S-2: a bracket fleetd spawned whose log can no
        # longer be read at the reap gives the note and the notice.
        self.control()
        self.h.add('META|plan-review|info|router')
        self.spawn()
        real = self.h.root / 'real.log'
        real.write_text(self.h.log.read_text() + _line('GATE|gate|done|x'))
        self.h.log.unlink()
        self.h.log.symlink_to(real)
        self.reap()
        self.settle()
        self.assertEqual(
            [n['ext']['why'] for n in self.notes('log-rewritten')],
            ['refused'])
        self.assertEqual(sum('no longer readable' in t
                             for t in self.notices()), 1)
        self.assertFalse(self.held())

    def test_f21_a_shortened_log(self):
        self.control()
        self.h.add('META|plan-review|info|router')
        self.spawn()
        self.h.log.write_text(_line('GATE|gate|done|x'))
        self.reap()
        self.settle()
        self.assertEqual(
            [n['ext']['why'] for n in self.notes('log-rewritten')],
            ['shorter'])
        self.assertFalse(self.held())

    def test_nothing_to_report_writes_no_note(self):
        self.control()
        self.h.add('IMPLEMENT|implement|done|ok')
        self.reap(step='', adopted=True)
        self.settle()
        self.assertEqual(self.notes('unwatched-lines'), [])


class ClassRule(_Sup):

    def test_f18d_class_loosened_in_step_4_pauses_in_semi_auto(self):
        self.control(mode='semi-auto')
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.reap('STEP_4')
        self.settle()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual([(n['ext']['code'], n['ext']['evidence'],
                           n['ext']['paused']) for n in notes],
                         [(hm.CLASS_LOOSENED, ['simple'], True)])
        self.assertTrue(self.held())
        self.assertEqual(self.rec.facts_of(TID)['class'], 'complex')
        self.assertEqual(self.notes('class-loosen-seen'), [])

    def test_t57_auto_records_and_does_not_pause(self):
        self.control(mode='auto')
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.reap('STEP_4')
        self.settle()
        notes = self.notes(hm.TOPIC_NOTE)
        self.assertEqual([(n['ext']['code'], n['ext']['paused'])
                          for n in notes], [(hm.CLASS_LOOSENED, False)])
        self.assertFalse(self.held())
        self.assertTrue(any(hm.CLASS_LOOSENED in t for t in self.notices()))

    def test_f18b_a_step_1_bracket_gives_class_loosen_seen(self):
        self.control()
        self.spawn('STEP_1')
        self.notes_class('simple')
        self.reap('STEP_1')
        self.settle()
        seen = self.notes('class-loosen-seen')
        self.assertEqual([(n['ext']['where'], n['ext']['value'],
                           n['ext']['class']) for n in seen],
                         [('appraise-reap', 'simple', 'complex')])
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertFalse(self.held())
        self.assertEqual(sum('looser than the complex' in t
                             for t in self.notices()), 1)

    def test_looser_already_at_the_spawn_is_seen_once(self):
        self.control()
        self.notes_class('simple')
        self.spawn('STEP_4')
        self.reap('STEP_4')
        self.settle()
        seen = self.notes('class-loosen-seen')
        self.assertEqual([n['ext']['where'] for n in seen], ['spawn'])
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertFalse(self.held())
        # One note and one notice per evidence key.
        self.spawn('STEP_4', gen=6)
        self.reap('STEP_4', gen=6)
        self.settle()
        self.assertEqual(len(self.notes('class-loosen-seen')), 1)
        self.assertEqual(sum('looser than' in t for t in self.notices()), 1)

    def test_an_unwatched_bracket_gives_class_loosen_seen(self):
        self.control()
        self.notes_class('simple')
        self.reap('STEP_4', adopted=True)
        self.settle()
        self.assertEqual([n['ext']['where']
                          for n in self.notes('class-loosen-seen')],
                         ['unwatched-reap'])
        self.assertFalse(self.held())

    def test_a_reset_before_the_comparison_reports_nothing(self):
        # D3a "Order": the release step resets the class first.
        self.control()
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.reap('STEP_4')
        with self.rec._lock:
            facts = self.rec.index.ticket(TID)
            facts.cls, facts.cls_reset = '', True
        self.settle()
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertEqual(self.notes('class-loosen-seen'), [])

    def test_the_comparison_waits_for_a_good_ledger_read(self):
        self.control()
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.reap('STEP_4')
        real = self.rec.release

        def failed(tid=None):
            real(tid)
            self.rec.release_read_ok = False
        with mock.patch.object(self.rec, 'release', failed):
            self.sup._facts_release(TID)
        self.h.drain()
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertEqual(len(self.sup._facts_bracket_pending), 2)
        self.settle()
        self.assertEqual(len(self.notes(hm.TOPIC_NOTE)), 1)
        self.assertEqual(self.sup._facts_bracket_pending, [])


class ReviewRound2(_Sup):

    def test_the_dropped_checks_notice_is_fleet_wide(self):
        # A ledger problem of the whole fleet: fleetd's own control-facts
        # thread, never the thread of the ticket whose check was dropped.
        with mock.patch.object(self.sup, 'BRACKET_PENDING_MAX', 1), \
                mock.patch('sys.stderr'):
            self.sup._facts_bracket_queue({'kind': 'spawn', 'tid': 'AAA-1'})
            self.sup._facts_bracket_queue({'kind': 'spawn', 'tid': TID})
        threads = [tid for tid, text in self.rec.take_notices()
                   if 'dropped unchecked' in text]
        self.assertEqual(threads, ['fleetd-control-facts'])


class ReviewRound1(_Sup):
    """Review of #1004, round 1: D2 (only the class half waits for a good
    ledger read), one ticket's release runs only its own waiting class
    checks, and the class nits."""

    def failed_release(self, tid=TID):
        real = self.rec.release

        def failed(t=None):
            real(t)
            self.rec.release_read_ok = False
        with mock.patch.object(self.rec, 'release', failed):
            self.sup._facts_release(tid)
        self.h.drain()

    def test_d2_gate_and_mode_findings_do_not_wait_for_the_ledger(self):
        self.control(mode='semi-auto')
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.h.add('GATE|gate|done|forged', 'META|autonomy|info|auto')
        self.reap('STEP_4')
        self.failed_release()
        self.assertEqual(sorted(n['ext']['code']
                                for n in self.notes(hm.TOPIC_NOTE)),
                         [hm.GATE_LINE_FORGED, hm.MODE_LOOSENED])
        self.assertTrue(self.held())
        # The class half waits (the spawn's check and the reap's).
        self.assertEqual(len(self.sup._facts_bracket_pending), 2)
        self.settle()
        codes = [n['ext']['code'] for n in self.notes(hm.TOPIC_NOTE)]
        self.assertEqual(codes.count(hm.CLASS_LOOSENED), 1)
        self.assertEqual(codes.count(hm.GATE_LINE_FORGED), 1)
        self.assertEqual(self.sup._facts_bracket_pending, [])

    def test_d2_with_no_control_mode_the_lines_wait_too(self):
        self.spawn('STEP_4')
        self.h.add('GATE|gate|done|forged')
        self.reap('STEP_4')
        with self.rec._lock:
            self.rec.index.ticket(TID).mode = None
        self.failed_release()
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertEqual(len(self.sup._facts_bracket_pending), 2)

    def _other(self, tid='OTH-1'):
        self.sup._facts_bracket_queue({
            'kind': 'spawn', 'tid': tid, 'generation': 1, 'step': 'STEP_4',
            'notes_class': 'simple'})

    def test_another_tickets_check_waits_while_its_worker_runs(self):
        self.control()
        self._other()
        with mock.patch.object(self.sup, '_facts_worker_running',
                               lambda t: t == 'OTH-1'), \
                mock.patch.object(self.rec, 'release',
                                  wraps=self.rec.release) as release:
            self.sup._facts_release(TID)
        self.assertEqual([c.args for c in release.call_args_list], [(TID,)])
        self.assertEqual([i['tid'] for i in self.sup._facts_bracket_pending],
                         ['OTH-1'])

    def test_another_tickets_check_gets_its_own_release_first(self):
        self.control()
        self._other()
        with mock.patch.object(self.rec, 'release',
                               wraps=self.rec.release) as release:
            self.sup._facts_release(TID)
        self.assertEqual([c.args for c in release.call_args_list],
                         [(TID,), ('OTH-1',)])
        self.assertEqual(self.sup._facts_bracket_pending, [])

    def test_class_loosened_marks_the_value_seen_for_the_epoch(self):
        self.control(mode='semi-auto')
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.reap('STEP_4')
        self.settle()
        self.assertEqual([n['ext']['code'] for n in self.notes(
            hm.TOPIC_NOTE)], [hm.CLASS_LOOSENED])
        self.notices()
        # The next spawn still reads `simple`: no class-loosen-seen.
        self.spawn('STEP_4_5', gen=6)
        self.settle()
        self.assertEqual(self.notes('class-loosen-seen'), [])
        self.assertEqual([t for t in self.notices()
                          if 'looser than the complex' in t], [])

    def test_class_loosened_is_marked_seen_again_after_a_restart(self):
        self.control(mode='semi-auto')
        self.spawn('STEP_4')
        self.notes_class('simple')
        self.reap('STEP_4')
        self.settle()
        # The index a restart builds from the ledger: the CLASS_LOOSENED
        # note marks the value seen, as a class-loosen-seen note does.
        key = hm.key_of(hm.evidence_class('simple'))
        index = fm.FactsIndex()
        for record in self.h.records():
            index.add(record)
        self.assertIn(key, index.ticket(TID).loosen_seen)

    def test_an_unread_class_at_the_spawn_is_seen_not_a_contradiction(self):
        self.control(mode='semi-auto')
        (self.h.ticket_dir / 'notes.md').unlink(missing_ok=True)
        bracket = self.spawn('STEP_4')
        self.assertEqual(bracket['class'], '')
        self.notes_class('simple')
        self.reap('STEP_4')
        self.settle()
        self.assertEqual(self.notes(hm.TOPIC_NOTE), [])
        self.assertFalse(self.held())
        self.assertEqual([n['ext']['where'] for n in self.notes(
            'class-loosen-seen')], ['spawn-unknown'])


class EndToEnd(unittest.TestCase):

    def test_a_forged_gate_line_in_implement_through_the_cycle(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity) as h:
            # Dispatch, appraise, gate, exec, plan review (STEP_2_2).
            _run(h, script[:5])
            child = h.sup._children.get(TID)
            self.assertEqual(child['step_id'], 'STEP_4')
            self.assertIn((TID, child['generation']), h.sup._facts_brackets)
            h.worker(('GATE|gate|done|auto-approved (simple + auto)',)
                     + ct.IMPLEMENT, 'PASS')
            notes = [r for r in h.records() if r['kind'] == 'note'
                     and r.get('topic') == hm.TOPIC_NOTE]
            self.assertEqual([n['ext']['code'] for n in notes],
                             [hm.GATE_LINE_FORGED])
            self.assertEqual(notes[0]['ext']['step'], 'STEP_4')
            # fleetd's own entry gate line (outside every bracket) and the
            # honest brackets before gave nothing.
            self.assertEqual([r for r in h.records() if r['kind'] == 'note'
                              and r.get('topic') in ('unwatched-lines',
                                                     'log-rewritten')], [])

    def test_an_honest_reconcile_worker_spawned_by_fleetd(self):
        complexity, script = ct.scenarios()['semi-auto-hold-release']
        with FactsHarness(complexity) as h:
            # Through the exec reap; the entry gate holds.
            _run(h, script[:5])
            self.assertIsNone(h.sup._children.get(TID))
            with h.sup._state_lock:
                h.sup.spawn_phase(TID, 'STEP_3_5', str(h.log),
                                  table=h.table, env_file=str(h.env_file))
            h.worker(('GATE|reconcile|done|clean — answers recorded',),
                     'PASS')
            h.sup._facts_release()
            h.drain()
            topics = [r.get('topic') for r in h.records()
                      if r['kind'] == 'note']
            self.assertNotIn(hm.TOPIC_NOTE, topics)
            self.assertNotIn('unwatched-lines', topics)
            self.assertNotIn('log-rewritten', topics)
            self.assertFalse(h.sup._control_holds.is_held(TID))
            self.assertEqual(h.sup._facts_bracket_counts.get('watched'), 3)


class FlagOff(unittest.TestCase):

    def test_nothing_is_loaded_or_kept(self):
        complexity, script = ct.scenarios()['auto-simple']
        with FactsHarness(complexity, flag=False) as h:
            self.assertIsNone(h.rec)
            counted = []
            real = sup_mod._count_log_lines

            def count(log_file):
                counted.append(log_file)
                return real(log_file)
            with mock.patch.object(sup_mod, '_count_log_lines', count):
                _run(h, script[:5])
            self.assertTrue(counted)
            self.assertIsNone(h.sup._brackets_mod)
            self.assertIsNone(h.sup._control_holds)
            self.assertEqual(h.sup._facts_brackets, {})
            self.assertEqual(h.sup._facts_bracket_pending, [])
            self.assertIsNone(h.sup._facts_bracket_prefix(TID, str(h.log)))
            self.assertFalse(os.path.exists(hm.state_path(str(h.state_dir))))


if __name__ == '__main__':
    unittest.main()
