"""Tests for fleetd/facts.py (control-recorded-facts, slice 2).

The rules (tighten only), the question reader and keys, the `ext` check,
`approval_need` against the bash rule, and the recorder over a real ledger
in a scratch directory: busy and faulted ledgers (F3, F7), the pending
file, the late spawn record, policy records (F9, T92), epochs and baselines
(F13, F13b, F13c), the facts file (F1) and a restart that rebuilds the
facts from the ledger. No network, no model, no host setting read.
"""

import fcntl
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts as f  # noqa: E402
from fleetd import ledger as lg  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
LIB = REPO / 'ticket-auto-pipeline' / 'lib'
TABLE = Path(__file__).resolve().parent / 'fixtures' / 'approval-need.tsv'
TID = 'TST-7'


def _line(body):
    return f'2026-12-11T00:00:00Z|{body}'


# ── Pure rules ──────────────────────────────────────────────────────────────

class Rules(unittest.TestCase):

    def test_mode_from_lines_is_the_strictest(self):
        lines = [_line('META|autonomy|info|auto'),
                 _line('META|autonomy|info|semi-auto'),
                 _line('META|autonomy|info|auto')]
        self.assertEqual(f.mode_from_lines(lines), 'semi-auto')
        self.assertEqual(f.mode_from_lines([_line('META|autonomy|info|x')]),
                         'manual')
        self.assertEqual(f.mode_from_lines([_line('APPRAISE|a|done|x')]), '')

    def test_stricter_rules(self):
        self.assertEqual(f.stricter_mode('auto', 'manual'), 'manual')
        self.assertEqual(f.stricter_mode('semi-auto', 'auto'), 'semi-auto')
        self.assertEqual(f.stricter_mode('', 'auto'), 'auto')
        self.assertEqual(f.stricter_class('simple', 'complex'), 'complex')
        self.assertEqual(f.stricter_class('complex', 'simple'), 'complex')
        self.assertEqual(f.stricter_class('', 'simple'), 'simple')
        self.assertEqual(f.stricter_class('', ''), '')

    def test_class_from_notes_as_get_complexity(self):
        notes = b'# N\n\n## Complexity\n\n**Score:** complex\n'
        self.assertEqual(f.class_from_notes(notes), 'complex')
        self.assertEqual(f.class_from_notes(
            b'## Complexity\n**Score:** simple\r\n'), 'simple')
        # Further than three lines below the heading: not read.
        self.assertEqual(f.class_from_notes(
            b'## Complexity\na\nb\nc\n**Score:** simple\n'), '')
        self.assertEqual(f.class_from_notes(b'## Complexity\n**Score:** n/a\n'),
                         '')
        self.assertEqual(f.class_from_notes(
            b'## Complexity\n**Score:** simple\n## Complexity\n'
            b'**Score:** complex\n'), 'complex')

    def test_class_agrees_with_bash(self):
        cases = [b'## Complexity\n\n**Score:** simple\n',
                 b'## Complexity\n\n**Score:** complex\n**Weighted:** 3\n',
                 b'### Complexity axes\n**Score:** complex\n',
                 b'# none\n']
        for notes in cases:
            with self.subTest(notes=notes), tempfile.TemporaryDirectory() as d:
                Path(d, 'notes.md').write_bytes(notes)
                out = subprocess.run(
                    ['bash', '-c', 'source "$1/notes-parse.sh" >/dev/null 2>&1;'
                     ' get_complexity "$2" 2>/dev/null', 'bash', str(LIB), d],
                    capture_output=True, text=True, timeout=30,
                    env={'PATH': '/usr/bin:/bin', 'HOME': d})
                self.assertEqual(f.class_from_notes(notes),
                                 out.stdout.strip())

    def test_outcome_labels_and_prs(self):
        lines = [_line('META|outcome-label|info|Smooth'),
                 _line('META|outcome-label|info|Rough'),
                 _line('META|outcome-label|info|Smooth'),
                 _line('META|outcome-label|info|<b>odd</b>'),
                 _line('META|pr-created|info|{"pr":12,"url":"u",'
                       '"repo":"o/app"}'),
                 _line('META|pr-created|info|{"pr":"13","repo":"o/web"}'),
                 _line('META|pr-created|info|{"pr":12,"repo":"o/app"}'),
                 _line('META|pr-created|info|not json'),
                 _line('META|pr-created|info|{"pr":1,"repo":"no slash"}')]
        self.assertEqual(f.outcome_labels(lines), ['Smooth', 'Rough', 'other'])
        self.assertEqual(f.pr_pairs(lines), [('o/app', 12), ('o/web', 13)])


class ApprovalNeed(unittest.TestCase):
    """One case table for `facts.approval_need` and `_gate_approval_need`."""

    def rows(self):
        for line in TABLE.read_text().splitlines():
            if line.startswith('#') or not line.strip():
                continue
            parts = [('' if p == '-' else p) for p in line.split('\t')]
            yield tuple(parts)

    def test_python_rule_matches_the_table(self):
        count = 0
        for complexity, autonomy, open_human, need in self.rows():
            count += 1
            with self.subTest(case=(complexity, autonomy, open_human)):
                self.assertEqual(
                    f.approval_need(complexity, autonomy, open_human), need)
        self.assertGreater(count, 100)

    def test_bash_rule_matches_the_table(self):
        src = (LIB / 'gate-check.sh').read_text()
        start = src.index('_gate_approval_need() {')
        end = src.index('\n}\n', start) + 3
        # A tab is white space to `read`, so empty cells travel as `-`.
        script = src[start:end] + (
            '\nwhile IFS=$\'\\t\' read -r c a n; do\n'
            '  [ "$c" = - ] && c=""; [ "$a" = - ] && a=""; '
            '[ "$n" = - ] && n=""\n'
            '  printf "%s\\n" "$(_gate_approval_need "$c" "$a" "$n")"\n'
            'done\n')
        rows = list(self.rows())
        data = ''.join('\t'.join(x or '-' for x in r[:3]) + '\n'
                       for r in rows)
        out = subprocess.run(['bash', '-c', script], input=data,
                             capture_output=True, text=True, timeout=60,
                             env={'PATH': '/usr/bin:/bin'})
        self.assertEqual(out.stdout.splitlines(), [r[3] for r in rows])

    def test_int_counts(self):
        self.assertEqual(f.approval_need('complex', 'auto', 0), 'policy')
        self.assertEqual(f.approval_need('complex', 'auto', 1), 'human')
        self.assertEqual(f.approval_need('simple', 'auto', True), 'human')
        self.assertEqual(f.open_human_for_need('complex', 'auto', None),
                         'unreadable')
        self.assertEqual(f.open_human_for_need('simple', 'auto', None), 0)
        self.assertEqual(f.open_human_for_need('simple', 'auto', 3), 3)


# ── Questions ───────────────────────────────────────────────────────────────

NOTES = b'''# Notes
## Open Questions
- [needs-human] Which session store do we use for the login page?
- ~~[needs-human] Is the cache shared?~~ Decision: yes
- [x] [needs-human] Ticked one here
- **Q1:** [needs-human] Bold label question about things
* **[needs-human]** Bold tag question
1. [needs-human] Numbered question
- Q [needs-human] mid line
```
- [needs-human] fenced
```
### Sub
+ [ ] [NEEDS-HUMAN] upper case box
## Open questions (2):
- [needs-human] second section
## Other
- [needs-human] outside
'''


class Questions(unittest.TestCase):

    def test_reader_states_and_text(self):
        found = f.read_questions(NOTES)
        self.assertEqual(found, [
            ('open', 'Which session store do we use for the login page?'),
            ('answered', 'Is the cache shared? Decision: yes'),
            ('answered', 'Ticked one here'),
            ('open', 'Q1: Bold label question about things'),
            ('open', 'Bold tag question'),
            ('open', 'Numbered question'),
            ('open', 'upper case box'),
            ('open', 'second section'),
        ])

    def test_open_count_agrees_with_bash(self):
        cases = [NOTES, NOTES.replace(b'\n', b'\r\n'),
                 b'## Open Questions\n- [needs-human]\tTab after\n',
                 b'## open questions:\n- [needs-human] ~~x~~ still open\n',
                 b'## Open Questions\n- ~~**Q2:** [needs-human] q~~\n',
                 b'# none\n']
        for notes in cases:
            with self.subTest(notes=notes[:40]), \
                    tempfile.TemporaryDirectory() as d:
                Path(d, 'notes.md').write_bytes(notes)
                out = subprocess.run(
                    ['bash', '-c', 'source "$1/notes-parse.sh" >/dev/null 2>&1;'
                     ' get_open_needs_human_count "$2"', 'bash', str(LIB), d],
                    capture_output=True, text=True, timeout=30,
                    env={'PATH': '/usr/bin:/bin', 'HOME': d})
                self.assertEqual(str(f.open_count(notes)), out.stdout.strip())

    def keys(self, *texts, state='open'):
        return {f.question_key(t): {'text': t, 'state': state} for t in texts}

    def test_a_strike_with_a_tail_matches_its_key(self):
        q = 'Which session store do we use for the login page?'
        keys = self.keys(q)
        for tail in (' Decision: Redis', ' (resolved)'):
            bullets = [('answered', q + tail)]
            changes, present = f.match_questions(keys, bullets)
            self.assertEqual(changes, [])
            self.assertEqual(present, {f.question_key(q)})

    def test_an_extended_open_bullet_updates_the_text_in_place(self):
        keys = self.keys('Which cache is shared?')
        changes, _ = f.match_questions(
            keys, [('open', 'Which cache is shared? for sessions')])
        self.assertEqual(changes, [(f.question_key('Which cache is shared?'),
                                    'Which cache is shared? for sessions',
                                    'open', False)])

    def test_a_short_question_matches_only_exactly(self):
        keys = self.keys('Q?')
        changes, present = f.match_questions(keys,
                                             [('open', 'Q? for sessions')])
        self.assertEqual(len(changes), 1)
        self.assertTrue(changes[0][3])  # a new key
        self.assertNotIn(f.question_key('Q?'), present)

    def test_not_at_a_word_boundary_is_a_new_key(self):
        keys = self.keys('Which database engine')
        changes, _ = f.match_questions(keys,
                                       [('open', 'Which database engines?')])
        self.assertTrue(changes[0][3])

    def test_a_tie_matches_nothing(self):
        keys = self.keys('Which cache do we use here', 'Which cache do we use there')
        changes, present = f.match_questions(keys,
                                             [('open', 'Which cache do')])
        self.assertEqual(present, {f.question_key('Which cache do')})
        self.assertTrue(changes[0][3])

    def test_a_bullet_extending_a_released_key_is_new(self):
        keys = self.keys('Which cache is shared?', state='released')
        changes, _ = f.match_questions(
            keys, [('open', 'Which cache is shared? and who owns it')])
        self.assertTrue(changes[0][3])
        # The exact text is that key.
        changes, present = f.match_questions(
            keys, [('open', 'Which cache is shared?')])
        self.assertEqual(changes, [])
        self.assertEqual(present, {f.question_key('Which cache is shared?')})

    def test_open_bullets_win_a_key_over_answered_ones(self):
        q = 'Which session store do we use?'
        keys = self.keys(q)
        changes, present = f.match_questions(
            keys, [('answered', q + ' Decision: x'), ('open', q)])
        self.assertEqual(changes, [])
        self.assertEqual(present, {f.question_key(q)})

    def test_real_shapes(self):
        # The strings of test-gate-check.sh and test-reconcile-decide.sh.
        notes = (b'## Open Questions\n'
                 b'- ~~[needs-human] Which env should the fix target?~~ '
                 b'answered: staging\n'
                 b'- [needs-human] Should we also patch the legacy client?\n')
        found = f.read_questions(notes)
        self.assertEqual([s for s, _ in found], ['answered', 'open'])
        self.assertEqual(found[0][1], 'Which env should the fix target? '
                         'answered: staging')


# ── ext ─────────────────────────────────────────────────────────────────────

def _ext(**over):
    ext = {'ticket': TID, 'fact': 'class', 'value': 'complex', 'from': None,
           'source': 'first-sight', 'generation': 3, 'position': 'STEP_3',
           'epoch': 0, 'intent': '0' * 32}
    ext.update(over)
    return ext


class Ext(unittest.TestCase):

    def test_good_shapes(self):
        self.assertTrue(f.fact_ext_ok(_ext()))
        self.assertTrue(f.fact_ext_ok(_ext(_clock_back=True)))
        self.assertTrue(f.fact_ext_ok(_ext(
            fact='questions', value={'key': 'a' * 64, 'text': 'Q text',
                                     'state': 'open'})))
        self.assertTrue(f.fact_ext_ok(_ext(fact='outcome',
                                           value=['Smooth', 'Rough'])))
        self.assertTrue(f.fact_ext_ok(_ext(
            fact='pull-requests', value={'repo': 'o/a', 'number': 3})))

    def test_bad_shapes(self):
        for bad in (_ext(fact='colour'), _ext(value='simplest'),
                    _ext(source='worker'), _ext(epoch=-1), _ext(ticket='a b'),
                    _ext(extra=1), _ext(position='STEP 3'),
                    _ext(fact='outcome', value=['x' * 100]),
                    _ext(fact='mode', value='auto', **{'from': 'nope'}),
                    _ext(fact='questions', value={'key': 'zz', 'text': 'x',
                                                  'state': 'open'}),
                    {k: v for k, v in _ext().items() if k != 'intent'}):
            with self.subTest(bad=bad):
                self.assertFalse(f.fact_ext_ok(bad))

    def test_a_note_with_a_wrong_ext_changes_no_fact(self):
        index = f.FactsIndex()
        index.add({'kind': 'note', 'topic': f.TOPIC, 'ext': _ext()})
        index.add({'kind': 'note', 'topic': f.TOPIC,
                   'ext': _ext(fact='class', value='simple', source='x')})
        index.add({'kind': 'note', 'topic': f.TOPIC,
                   'ext': _ext(fact='mode', value='yes')})
        self.assertEqual(index.tickets[TID].cls, 'complex')
        self.assertEqual(index.tickets[TID].mode, '')
        self.assertEqual(index.skipped, 2)


# ── The recorder ────────────────────────────────────────────────────────────

class TicketsRoot(unittest.TestCase):
    """notes.md and the plan are found where the worker made the workspace:
    under the tickets root first, then under REPOS_ROOT."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.tickets = self.root / 'project'
        self.repos = self.root / 'repos'
        self.tickets.mkdir()
        self.repos.mkdir()

    def _workspace(self, where, plan='simple'):
        tdir = where / f'{TID}--thing'
        tdir.mkdir()
        (tdir / 'notes.md').write_bytes(
            b'# N\n\n## Complexity\n\n**Score:** complex\n')
        if plan == 'simple':
            (tdir / 'simple-fix.md').write_text('# Fix\n')
        elif plan == 'none':
            pass
        else:
            change = where / 'openspec' / 'changes' / f'{TID.lower()}-thing'
            change.mkdir(parents=True)
            (change / 'tasks.md').write_text('- [ ] 1.1 do it\n')
        return tdir

    def test_two_folders_found_under_the_tickets_root(self):
        tdir = self._workspace(self.tickets)
        self.assertEqual(f.ticket_dir(TID, str(self.repos),
                                      str(self.tickets)), str(tdir))
        self.assertIn(b'complex', f.read_notes(TID, str(self.repos),
                                               str(self.tickets)))
        sources = f.plan_sources(TID, str(self.repos), str(self.tickets))
        self.assertEqual((sources.ticket_dir, sources.plan),
                         (str(tdir), 'simple-fix'))

    def test_two_folders_openspec_plan_under_the_tickets_root(self):
        tdir = self._workspace(self.tickets, plan='openspec')
        sources = f.plan_sources(TID, str(self.repos), str(self.tickets))
        self.assertEqual(sources.ticket_dir, str(tdir))
        self.assertEqual(Path(sources.change_dir).parent.parent.parent,
                         self.tickets)

    def test_the_repos_root_calls_are_unchanged(self):
        # The old two-argument calls, as origin/main has them.
        tdir = self._workspace(self.repos, plan='openspec')
        self.assertEqual(f.ticket_dir(TID, str(self.repos)), str(tdir))
        self.assertIn(b'complex', f.read_notes(TID, str(self.repos)))
        sources = f.plan_sources(TID, str(self.repos))
        self.assertEqual(sources.ticket_dir, str(tdir))
        self.assertEqual(Path(sources.change_dir).parent.parent.parent,
                         self.repos)
        self.assertIsNone(f.ticket_dir(TID, str(self.tickets)))

    def test_repos_root_only_is_still_found(self):
        tdir = self._workspace(self.repos, plan='openspec')
        self.assertEqual(f.ticket_dir(TID, str(self.repos),
                                      str(self.tickets)), str(tdir))
        sources = f.plan_sources(TID, str(self.repos), str(self.tickets))
        self.assertEqual(sources.ticket_dir, str(tdir))

    def test_equal_folders_and_unknown_tickets_root_match_the_old_call(self):
        self._workspace(self.repos)
        for tickets in (str(self.repos), ''):
            self.assertEqual(f.ticket_dir(TID, str(self.repos), tickets),
                             f.ticket_dir(TID, str(self.repos)))
            self.assertEqual(f.plan_sources(TID, str(self.repos), tickets),
                             f.plan_sources(TID, str(self.repos)))

    def test_the_plan_change_comes_from_the_workspace_root(self):
        # The workspace under REPOS_ROOT, a change of that name only in the
        # tickets root: not this workspace's plan.
        self._workspace(self.repos, plan='none')
        change = self.tickets / 'openspec' / 'changes' / f'{TID.lower()}-x'
        change.mkdir(parents=True)
        self.assertIsNone(f.plan_sources(TID, str(self.repos),
                                         str(self.tickets)))
        # The workspace in the tickets root: its change, not REPOS_ROOT's.
        other = self.repos / 'openspec' / 'changes' / f'{TID.lower()}-y'
        other.mkdir(parents=True)
        shutil_dir = self.repos / f'{TID}--thing'
        for child in shutil_dir.iterdir():
            child.unlink()
        shutil_dir.rmdir()
        tdir = self._workspace(self.tickets, plan='none')
        sources = f.plan_sources(TID, str(self.repos), str(self.tickets))
        self.assertEqual((sources.ticket_dir, sources.change_dir),
                         (str(tdir), str(change)))

    def test_several_under_the_tickets_root_is_none(self):
        self._workspace(self.repos)
        (self.tickets / f'{TID}--a').mkdir()
        (self.tickets / f'{TID}--b').mkdir()
        self.assertIsNone(f.ticket_dir(TID, str(self.repos),
                                       str(self.tickets)))

    def test_the_recorder_reads_the_plan_under_the_tickets_root(self):
        self._workspace(self.tickets)
        rec = f.Recorder(self.root / 'ledger', self.root / 'pending',
                         self.root / 'facts',
                         repos_root=lambda tid: str(self.repos),
                         tickets_root=lambda tid: str(self.tickets),
                         threaded=False)
        self.assertIsNotNone(rec._plan_snapshot(TID))
        bare = f.Recorder(self.root / 'ledger', self.root / 'pending',
                          self.root / 'facts',
                          repos_root=lambda tid: str(self.repos),
                          threaded=False)
        self.assertIsNone(bare._plan_snapshot(TID))


class _Env:
    """A scratch control root, tickets root and a recorder over them."""

    def __init__(self, test, plan_bytes=b'# Simple fix\n', complexity='simple',
                 notes_extra=b''):
        self.tmp = tempfile.TemporaryDirectory(prefix='facts-test-')
        test.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repos = self.root / 'repos'
        self.tdir = self.repos / f'{TID}--thing'
        self.tdir.mkdir(parents=True)
        (self.tdir / 'simple-fix.md').write_bytes(plan_bytes)
        self.write_notes(complexity, notes_extra)
        self.ledger_dir = self.root / 'control-ledger'
        self.pending = self.root / 'ledger-pending.jsonl'
        self.facts_dir = self.root / 'ticket-facts'
        self.notices = []
        self.lines = []
        self.manifest = None
        self.seen = {}
        self.position = {}
        self.latest = {}

    def write_notes(self, complexity, extra=b''):
        (self.tdir / 'notes.md').write_bytes(
            b'# Notes\n\n## Complexity\n\n**Score:** '
            + complexity.encode() + b'\n' + extra)

    def recorder(self):
        return f.Recorder(
            self.ledger_dir, self.pending, self.facts_dir,
            repos_root=lambda tid: str(self.repos),
            manifest=lambda tid: self.manifest,
            worker_seen=lambda tid, gen: self.seen.get((tid, gen), False),
            position_of=lambda tid: self.position.get(tid, ''),
            latest_generation=lambda tid: self.latest.get(tid),
            notify=lambda tid, text: self.notices.append((tid, text)),
            log=self.lines.append, threaded=False)

    def gated(self, rec, generation=1, log=()):
        """The first entry gate, failing (no policy record): class and
        questions are recorded from here on (D3)."""
        rec.gate(TID, 'entry-gate', 1, generation, 'STEP_2_5',
                 self.obs(list(log)))

    _TRUSTED = object()

    def obs(self, log_lines=(), whole=False, step='', bracket=None,
            review_lines=_TRUSTED):
        """`review_lines`: by default the bracket, as fleetd's reap gives
        it for a bracket whose prefix hash still holds; None for an adopted
        worker or a rewritten log."""
        notes = f.read_notes(TID, str(self.repos))
        if review_lines is self._TRUSTED:
            review_lines = bracket
        return f.gather(list(log_lines), notes, step=step, bracket=bracket,
                        whole=whole, review_lines=review_lines)

    def records(self):
        found = lg.scan(str(self.ledger_dir))
        self_error = found.error
        assert self_error is None, self_error
        return found.records

    def notes_of(self, topic=f.TOPIC):
        return [r['ext'] for r in self.records()
                if r['kind'] == 'note' and r.get('topic') == topic]

    def policies(self, type_):
        return [r for r in self.records()
                if r['kind'] == 'policy' and r['type'] == type_]

    def facts_file(self):
        path = self.facts_dir / f'{TID}.facts'
        if not path.exists():
            return None
        return dict(line.split('=', 1)
                    for line in path.read_text().splitlines())


class Recording(unittest.TestCase):

    def test_facts_are_recorded_and_only_tighten(self):
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|semi-auto')], whole=True))
        env.gated(rec)
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual((facts['mode'], facts['class']),
                         ('semi-auto', 'complex'))
        # A looser mode line and a loosened class change nothing.
        env.write_notes('simple')
        rec.reaped(TID, 'STEP_1', 1, env.obs(
            [_line('META|autonomy|info|semi-auto'),
             _line('META|autonomy|info|auto')]))
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual((facts['mode'], facts['class']),
                         ('semi-auto', 'complex'))
        written = env.notes_of()
        self.assertEqual(sorted(n['fact'] for n in written),
                         ['class', 'mode'])
        self.assertEqual({n['source'] for n in written}, {'first-sight'})
        # A stricter line is taken.
        rec.reaped(TID, 'STEP_2', 2, env.obs(
            [_line('META|autonomy|info|manual')]))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['mode'], 'manual')
        self.assertEqual(env.notes_of()[-1]['from'], 'semi-auto')

    def test_restart_rebuilds_the_facts_from_the_ledger(self):
        env = _Env(self, complexity='complex', notes_extra=(
            b'\n## Open Questions\n- [needs-human] Which store is used?\n'))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto'),
             _line('META|outcome-label|info|Rough'),
             _line('META|pr-created|info|{"pr":4,"repo":"o/a"}')],
            whole=True))
        env.gated(rec)
        rec.drain_once()
        before = rec.facts_of(TID)
        again = env.recorder()
        again.drain_once()
        after = again.facts_of(TID)
        self.assertEqual(after, before)
        self.assertEqual(after['outcomes'], ['Rough'])
        self.assertEqual(after['prs_seen'], [('o/a', 4)])
        self.assertEqual(after['prs_verified'], [])
        self.assertEqual(len(after['questions']), 1)

    def test_outcome_labels_stay_when_deleted_from_the_log(self):
        # F5's control half: a label once seen stays in the list.
        env = _Env(self)
        rec = env.recorder()
        rec.reaped(TID, 'STEP_4', 4, env.obs(
            [_line('META|outcome-label|info|Rough')]))
        rec.drain_once()
        rec.reaped(TID, 'STEP_4', 5, env.obs(
            [_line('META|outcome-label|info|Smooth')]))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['outcomes'], ['Rough', 'Smooth'])

    def test_pull_requests_only_from_their_brackets(self):
        # F12: two repositories, both in the set; a pr-created line in
        # another step's bracket adds nothing.
        env = _Env(self)
        rec = env.recorder()
        prs = [_line('META|pr-created|info|{"pr":1,"repo":"o/a"}'),
               _line('META|pr-created|info|{"pr":2,"repo":"o/b"}')]
        rec.reaped(TID, 'STEP_4', 4, env.obs(prs, step='STEP_4',
                                             bracket=prs))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['prs_seen'], [])
        rec.reaped(TID, 'STEP_4_5', 5, env.obs(prs, step='STEP_4_5',
                                               bracket=prs))
        rec.drain_once()
        # Seen, not verified (slice 4a): this recorder reads nothing.
        self.assertEqual(rec.facts_of(TID)['prs_seen'],
                         [('o/a', 1), ('o/b', 2)])
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [])

    def test_phase_spawn_record_and_its_idempotence(self):
        env = _Env(self)
        rec = env.recorder()
        rec.spawned(TID, 'STEP_1', 1)
        rec.spawned(TID, 'STEP_1', 1)
        rec.drain_once()
        spawns = env.policies('phase-spawn')
        self.assertEqual(len(spawns), 1)
        record = spawns[0]
        self.assertEqual((record['rule'], record['answer'],
                          record['generation'], record['position']),
                         ('phase-dispatch', 'allow', 1, 'STEP_1'))
        self.assertEqual(record['content']['position'], 'STEP_1')
        self.assertRegex(record['content']['plan_id'], r'^[0-9a-f]{64}$')
        rec.reaped(TID, 'STEP_1', 1, {})
        rec.drain_once()
        self.assertEqual(len(env.policies('phase-spawn')), 1)
        rec.spawned(TID, 'STEP_5#1', 2)
        rec.drain_once()
        self.assertEqual(env.policies('phase-spawn')[-1]['position'],
                         'STEP_5#1')

    def test_a_crash_between_spawn_and_record_is_written_late(self):
        env = _Env(self)
        rec = env.recorder()
        # No `spawned` call: the process stopped before the record.
        rec.reaped(TID, 'STEP_2', 7, {})
        rec.drain_once()
        spawns = env.policies('phase-spawn')
        self.assertEqual(len(spawns), 1)
        self.assertTrue(spawns[0]['ext']['late'])
        self.assertEqual(spawns[0]['generation'], 7)

    def test_busy_ledger_never_stops_a_spawn_and_appends_later(self):
        # F7: another process holds the ledger lock.
        env = _Env(self)
        rec = env.recorder()
        rec.drain_once()  # genesis
        fd = os.open(env.ledger_dir / lg.LOCK_NAME, os.O_RDWR)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        rec.spawned(TID, 'STEP_1', 1)
        self.assertEqual(rec.drain_once(), 0)
        self.assertEqual(env.pending.read_text().count('phase-spawn'), 1)
        self.assertEqual(rec.health()['pending'], 1)
        fcntl.flock(fd, fcntl.LOCK_UN)
        self.assertEqual(rec.drain_once(), 1)
        self.assertFalse(env.pending.exists())
        self.assertEqual(len(env.policies('phase-spawn')), 1)

    def test_a_faulted_ledger_keeps_memory_and_tells_once(self):
        # F3: a ledger that fails its check at open.
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        rec.drain_once()
        with open(env.ledger_dir / lg.FIRST_FILE, 'ab') as fh:
            fh.write(b'{"torn"')
        rec = env.recorder()
        rec.spawned(TID, 'STEP_1', 1)
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        env.gated(rec)
        rec.drain_once()
        rec.drain_once()
        self.assertEqual(rec.state, 'fault')
        self.assertEqual(len(env.notices), 1)
        self.assertIn('verify', env.notices[0][1])
        # Memory keeps working; the file says the facts are not to be used.
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        self.assertEqual(env.facts_file()['CONTROL_FACTS_STATE'],
                         'unavailable')
        self.assertEqual(env.pending.read_text().count('phase-spawn'), 1)
        self.assertEqual(rec.health()['state'], 'fault')

    def test_a_planted_pending_line_is_dropped(self):
        env = _Env(self)
        env.ledger_dir.mkdir()
        env.seen[(TID, 4)] = True
        env.seen[(TID, 3)] = True
        env.latest[TID] = 4
        env.position[TID] = 'STEP_4'
        env.pending.write_text('\n'.join([
            # A worker of the store at the current position, but not the
            # newest generation (S7).
            json.dumps({'k': 'phase-spawn', 'tid': TID, 'position': 'STEP_4',
                        'generation': 3, 'late': False}),
            json.dumps({'k': 'phase-spawn', 'tid': TID, 'position': 'STEP_4',
                        'generation': 4, 'late': False}),
            # No worker of that generation in the store.
            json.dumps({'k': 'phase-spawn', 'tid': TID, 'position': 'STEP_4',
                        'generation': 9, 'late': False}),
            # Not the store's position.
            json.dumps({'k': 'phase-spawn', 'tid': TID, 'position': 'STEP_6',
                        'generation': 4, 'late': False}),
            # Never drained: a decision, a policy approval, a fact.
            json.dumps({'k': 'decision', 'tid': TID}),
            json.dumps({'k': 'plan-approval', 'tid': TID}),
            json.dumps({'k': 'observe', 'tid': TID,
                        'obs': {'class': 'simple'}}),
            'not json',
        ]) + '\n')
        rec = env.recorder()
        rec.drain_once()
        spawns = env.policies('phase-spawn')
        self.assertEqual([(r['position'], r['generation']) for r in spawns],
                         [('STEP_4', 4)])
        # After a restart the record is late; the line's own flag is not
        # read.
        self.assertTrue(spawns[0]['ext']['late'])
        self.assertEqual(rec.health()['dropped_intents'], 7)
        self.assertEqual(env.notes_of(), [])

    def test_a_single_plan_file_over_the_file_limit_is_a_note(self):
        # One file over content_id's 1 MiB file limit cannot be hashed: a
        # `plan-unreadable` note, never a wait and never an exception.
        env = _Env(self, plan_bytes=b'x' * (2 * 1024 * 1024 - 10))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        self.assertEqual(env.policies('plan-approval'), [])
        self.assertEqual(len(env.notes_of(f.TOPIC_PLAN_UNREADABLE)), 1)

    def test_policy_record_at_the_gate_and_on_a_changed_plan(self):
        # T92: the plan changes after the gate; the next spawn records a
        # fresh policy approval; an unchanged plan records nothing more.
        env = _Env(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        plans = env.policies('plan-approval')
        self.assertEqual([p['rule'] for p in plans], ['entry-gate'])
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL_CONTENT_ID'],
                         plans[0]['content_id'])
        rec.spawned(TID, 'STEP_4', 3)
        rec.drain_once()
        self.assertEqual(len(env.policies('plan-approval')), 1)
        (env.tdir / 'simple-fix.md').write_text('# Simple fix, amended\n')
        rec.spawned(TID, 'STEP_4_5', 4)
        rec.drain_once()
        plans = env.policies('plan-approval')
        self.assertEqual([p['rule'] for p in plans],
                         ['entry-gate', 'plan-changed'])
        self.assertNotEqual(plans[0]['content_id'], plans[1]['content_id'])

    def test_a_2_mib_plan_gets_its_policy_record(self):
        # F9: a 2 MiB openspec plan in auto: a policy record, no hold.
        env = _Env(self)
        (env.tdir / 'simple-fix.md').unlink()
        change = env.repos / 'openspec' / 'changes' / f'{TID.lower()}-thing'
        change.mkdir(parents=True)
        for i in range(3):
            (change / f'part-{i}.md').write_bytes(b'y' * (700 * 1024))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        plans = env.policies('plan-approval')
        self.assertEqual(len(plans), 1)
        self.assertEqual(env.notes_of(f.TOPIC_PLAN_UNREADABLE), [])

    def test_no_policy_record_when_a_person_is_needed(self):
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|semi-auto')], whole=True))
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'human'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        self.assertEqual(env.policies('plan-approval'), [])
        self.assertEqual(env.notes_of(f.TOPIC_RULE_MISMATCH), [])

    def test_rule_mismatch_is_a_note_and_one_notice(self):
        # The class was complex when control first saw it; notes.md now
        # says simple, and the bash gate passed on a policy approval.
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|semi-auto')], whole=True))
        env.gated(rec)
        rec.drain_once()
        env.write_notes('simple')
        env.manifest = {'stage': 'Ready', 'approved': True,
                        'approval_provenance': 'policy'}
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        # The same gate again (a re-run) tells no one twice.
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        # One note per gate run, one notice per ticket, gate and plan.
        notes = env.notes_of(f.TOPIC_RULE_MISMATCH)
        self.assertEqual(len(notes), 2)
        self.assertEqual((notes[0]['bash'], notes[0]['fleetd']),
                         ('policy', 'human'))
        self.assertEqual(env.policies('plan-approval'), [])
        # Posted by the main thread (`take_notices`), never by the drain.
        self.assertEqual(env.notices, [])
        notices = rec.take_notices()
        self.assertEqual(len(notices), 1)
        self.assertEqual(rec.take_notices(), [])
        self.assertEqual(rec.health()['rule_mismatch'], 2)

    def test_a_lock_held_across_a_spawn_takes_no_baseline(self):
        # F13b: the class stays complex.
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        env.gated(rec)
        rec.drain_once()
        fd = os.open(env.ledger_dir / lg.LOCK_NAME, os.O_RDWR)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        rec.spawned(TID, 'STEP_2', 2)
        env.write_notes('simple')
        rec.reaped(TID, 'STEP_2', 2, env.obs())
        rec.drain_once()
        fcntl.flock(fd, fcntl.LOCK_UN)
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        again = env.recorder()
        again.start_tickets([(TID, 2, env.obs(whole=True))])
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['class'], 'complex')

    def test_a_failed_terminal_starts_no_epoch(self):
        # F13c: the ticket stops (a failure, a gate-stop, a cancel outside
        # fleetd's finalize), is queued again and re-appraised simple. A
        # `stopped` terminal is recorded and ends no epoch: complex stays.
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        env.gated(rec)
        rec.spawned(TID, 'STEP_4', 1)
        rec.drain_once()
        self.assertIsNotNone(env.facts_file())
        rec.terminal(TID, 1, 'stopped')
        rec.drain_once()
        self.assertIsNone(env.facts_file())
        self.assertEqual(env.notes_of(f.TOPIC_TERMINAL)[0]['outcome'],
                         'stopped')
        env.write_notes('simple')
        rec.first_dispatch(TID, 2, env.obs(whole=True))
        env.gated(rec, generation=2)
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual((facts['epoch'], facts['class']), (0, 'complex'))
        # The file comes back, with no false "missing" note (S8).
        self.assertEqual(env.facts_file()['CONTROL_CLASS'], 'complex')
        self.assertEqual(env.notes_of(f.TOPIC_FILE_MISSING), [])
        again = env.recorder()
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['class'], 'complex')

    def test_a_new_epoch_only_after_done(self):
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        env.gated(rec)
        rec.terminal(TID, 1, 'done')
        rec.drain_once()
        env.write_notes('simple')
        # A dispatch at the same generation is not a new epoch.
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['class'], 'complex')
        rec.first_dispatch(TID, 2, env.obs(whole=True))
        env.gated(rec, generation=2)
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual((facts['epoch'], facts['class']), (1, 'simple'))
        again = env.recorder()
        again.drain_once()
        self.assertEqual(again.facts_of(TID)['class'], 'simple')

    def _blind(self, env, act, late=None, make=None):
        """A new fleetd whose ledger stays busy past the limit (a fault
        before the first read: memory keeps working), `act(rec)` while it
        is, then the first read (`late(rec)` just before it)."""
        rec = (make or env.recorder)()
        now = [1000.0]
        rec._clock = lambda: now[0]
        with mock.patch.object(
                lg.Ledger, 'run_locked',
                lambda self, action: lg.Result(lg.LEDGER_BUSY)):
            rec.drain_once()
            now[0] += f.OPEN_BUSY_FAULT_SECS + 1
            rec.drain_once()
            self.assertEqual(rec.state, 'fault')
            act(rec)
            rec.drain_once()
        if late is not None:
            late(rec)
        rec.drain_once()
        self.assertEqual(rec.state, 'ok')
        return rec

    def _run(self, env, rec, generation, done=True):
        rec.first_dispatch(TID, generation, env.obs(whole=True))
        env.gated(rec, generation=generation)
        if done:
            rec.terminal(TID, generation, 'done')
        rec.drain_once()

    def _both(self, env, rec):
        """(epoch, class) of this recorder and of one rebuilt from the
        ledger."""
        again = env.recorder()
        again.drain_once()
        return [(r.facts_of(TID)['epoch'], r.facts_of(TID)['class'])
                for r in (rec, again)]

    def test_a_dispatch_before_the_first_read_is_a_new_epoch(self):
        # The ledger holds a run that ended `done`; the dispatch of the
        # next one is applied before the ledger could be read.
        env = _Env(self, complexity='complex')
        self._run(env, env.recorder(), 1)
        env.write_notes('simple')
        rec = self._blind(env, lambda r: self._run(env, r, 2, done=False))
        self.assertEqual(self._both(env, rec), [(1, 'simple')] * 2)
        self.assertEqual(
            [e['epoch'] for e in env.notes_of() if e['fact'] == 'class'],
            [0, 1])

    def test_a_dispatch_before_the_first_read_counts_from_the_ledger(self):
        env = _Env(self)
        rec = env.recorder()
        self._run(env, rec, 1)
        self._run(env, rec, 2)
        self.assertEqual(rec.facts_of(TID)['epoch'], 1)
        rec = self._blind(env, lambda r: self._run(env, r, 3, done=False))
        self.assertEqual(self._both(env, rec), [(2, 'simple')] * 2)

    def test_facts_before_the_first_read_join_the_run_that_goes_on(self):
        # The ledger's latest run has not ended: no new epoch, and what
        # was seen before the read is recorded for that run.
        env = _Env(self)
        rec = env.recorder()
        self._run(env, rec, 1)
        self._run(env, rec, 2, done=False)
        env.write_notes('complex')
        rec = self._blind(env, lambda r: self._run(env, r, 3, done=False))
        self.assertEqual(self._both(env, rec), [(1, 'complex')] * 2)

    def test_a_run_that_ends_before_the_first_read_is_counted_once(self):
        # The ledger's run goes on, ends and is dispatched again, all
        # before the read: one new epoch, not two.
        env = _Env(self)
        self._run(env, env.recorder(), 1, done=False)

        def act(rec):
            rec.terminal(TID, 1, 'done')
            rec.drain_once()
            self._run(env, rec, 2, done=False)
        rec = self._blind(env, act)
        self.assertEqual(self._both(env, rec), [(1, 'simple')] * 2)

    def test_a_bare_dispatch_before_the_first_read_is_a_new_epoch(self):
        env = _Env(self)
        self._run(env, env.recorder(), 1)

        def act(rec):
            rec.first_dispatch(TID, 2, {})
        rec = self._blind(env, act)
        self.assertEqual(rec.facts_of(TID)['epoch'], 1)

    def test_a_note_waiting_at_the_first_read_gets_the_ledger_s_epoch(self):
        # Submitted by the main thread from the blank index (epoch 0) and
        # still waiting when the ledger is read.
        env = _Env(self)
        rec = env.recorder()
        self._run(env, rec, 1)
        self._run(env, rec, 2, done=False)
        head = rec._head_seq()

        def late(rec):
            rec._submit({'k': 'reap-mark', 'tid': TID, 'ext': {
                'ticket': TID, 'epoch': rec.epoch_of(TID),
                'generation': 3, 'reap_seq': head}})
        self._blind(env, lambda r: self._run(env, r, 3, done=False), late)
        self.assertEqual(
            [e['epoch'] for e in env.notes_of(f.TOPIC_REAP_MARK)][-1:], [1])

    def test_managed_a_note_before_the_first_read_joins_the_ledger_s_run(
            self):
        # Managed, only a start record begins a run. The ledger holds run
        # 1; what is noted before the first read is recorded for run 1,
        # and no run 2 is begun.
        env = _Env(self)

        def managed():
            return f.Recorder(
                env.ledger_dir, env.pending, env.facts_dir,
                repos_root=lambda tid: str(env.repos),
                manifest=lambda tid: None, log=env.lines.append,
                threaded=False, assurance=lambda: 'enforced', managed=True)
        rec = managed()
        rec.drain_once()
        self.assertEqual(
            rec.record_start(TID, 1, '2026-12-08T10:05:00Z', 1, 0), '')
        self.assertEqual(rec.epoch_of(TID), 1)
        before = len(env.notes_of())
        auto = [_line('META|autonomy|info|auto')]

        def act(rec):
            rec.start_tickets([(TID, 2, env.obs(auto, whole=True))])
            rec.first_dispatch(TID, 2, env.obs(auto, whole=True))
        rec = self._blind(env, act, make=managed)
        added = env.notes_of()[before:]
        self.assertTrue(added)
        self.assertEqual({e['epoch'] for e in added}, {1})
        again = managed()
        again.drain_once()
        for one in (rec, again):
            self.assertEqual(one.epoch_of(TID), 1)
            self.assertEqual(one.facts_of(TID)['mode'], 'auto')

    def test_a_new_epoch_with_the_same_plan_gets_its_approval(self):
        # S2: the plan did not change between the epochs; the new epoch
        # still has a policy approval.
        env = _Env(self)
        rec = env.recorder()
        auto = [_line('META|autonomy|info|auto')]
        rec.first_dispatch(TID, 1, env.obs(auto, whole=True))
        rec.gate(TID, 'entry-gate', 0, 1, 'STEP_2_5', env.obs())
        rec.terminal(TID, 1, 'done')
        rec.drain_once()
        rec.first_dispatch(TID, 2, env.obs(auto, whole=True))
        rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual(facts['epoch'], 1)
        self.assertIsNotNone(facts['policy_plan'])
        self.assertEqual(env.facts_file()['CONTROL_APPROVAL'], 'policy')

    def test_start_baseline_of_a_ticket_control_did_not_watch(self):
        # F13: the flag turned on with a ticket at STEP_4.
        env = _Env(self, complexity='complex')
        rec = env.recorder()
        log = [_line('META|autonomy|info|auto'),
               _line('META|outcome-label|info|Smooth'),
               _line('META|pr-created|info|{"pr":9,"repo":"o/a"}')]
        rec.start_tickets([(TID, 4, env.obs(log, whole=True), 'STEP_4')])
        rec.drain_once()
        notes = env.notes_of()
        self.assertEqual({n['source'] for n in notes}, {'baseline'})
        self.assertEqual(sorted(n['fact'] for n in notes),
                         ['class', 'mode', 'outcome', 'pull-requests'])
        self.assertEqual(env.facts_file()['CONTROL_MODE'], 'auto')
        # On, off, on: the generation moved by more than one spawn while
        # control did not watch, so a second baseline (stricter only).
        rec.spawned(TID, 'STEP_4', 5)
        rec.drain_once()
        again = env.recorder()
        env.write_notes('simple')
        again.start_tickets([(TID, 9, env.obs(
            log + [_line('META|outcome-label|info|Rough'),
                   _line('META|pr-created|info|{"pr":7,"repo":"o/b"}')],
            whole=True), 'STEP_4')])
        again.drain_once()
        facts = again.facts_of(TID)
        self.assertEqual(facts['class'], 'complex')
        self.assertEqual(facts['outcomes'], ['Smooth', 'Rough'])
        # Slice 4a: a start reads pull requests on GitHub, so the whole
        # log's candidates join the seen set (M1 held only until slice 4a);
        # none is verified without fleetd's own read.
        self.assertEqual(facts['prs_seen'], [('o/a', 9), ('o/b', 7)])
        self.assertEqual(facts['prs_verified'], [])
        # Watched the whole time: no second baseline.
        third = env.recorder()
        third.start_tickets([(TID, 6, env.obs(
            [_line('META|outcome-label|info|Hard')], whole=True), 'STEP_4')])
        third.drain_once()
        self.assertNotIn('Hard', third.facts_of(TID)['outcomes'])

    def test_the_facts_file(self):
        # F1: a deleted file is written again at the next boundary, with a
        # note; the file is removed at the terminal.
        env = _Env(self)
        rec = env.recorder()
        self.assertTrue(rec.ensure_file(TID))
        first = env.facts_file()
        self.assertEqual(list(first), list(f.FILE_NAMES))
        self.assertEqual((first['CONTROL_FACTS_V'], first['CONTROL_FACTS_REV'],
                          first['CONTROL_MODE']), ('1', '0', ''))
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        rec.spawned(TID, 'STEP_1', 1)
        rec.drain_once()
        now = env.facts_file()
        self.assertEqual((now['CONTROL_MODE'], now['CONTROL_CLASS'],
                          now['CONTROL_POSITION'],
                          now['CONTROL_WORKER_RUNNING'],
                          now['CONTROL_FACTS_GEN']),
                         ('auto', '', 'STEP_1', '1', '1'))
        (env.facts_dir / f'{TID}.facts').unlink()
        rec.reaped(TID, 'STEP_1', 1, env.obs())
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_WORKER_RUNNING'], '0')
        self.assertEqual(len(env.notes_of(f.TOPIC_FILE_MISSING)), 1)
        rec.terminal(TID, 1, 'done')
        rec.drain_once()
        self.assertIsNone(env.facts_file())
        self.assertEqual(env.notes_of(f.TOPIC_TERMINAL)[0]['outcome'],
                         'done')

    def test_a_facts_file_that_is_not_written_is_counted_and_told(self):
        # The writer answers with a result and does not raise: a refused
        # write is counted, and one log line names the file while it lasts.
        env = _Env(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        rec.drain_once()
        path = env.facts_dir / f'{TID}.facts'
        before = path.read_text()
        refused = f.wf.Result(False, None, 'no-room')

        def told():
            return [line for line in env.lines if str(path) in line]
        with mock.patch.object(f.wf, 'write_atomic_path',
                               lambda *a, **k: refused):
            rec._write_file(TID)
            rec._write_file(TID)
        self.assertEqual(rec.counts['file_write_failed'], 2)
        self.assertEqual(len(told()), 1, env.lines)
        self.assertIn('no-room', told()[0])
        self.assertEqual(path.read_text(), before)
        # A folder at the name: the real writer refuses, nothing raises.
        path.unlink()
        path.mkdir()
        rec._write_file(TID)
        self.assertEqual(rec.counts['file_write_failed'], 3)
        self.assertEqual(env.notes_of(f.TOPIC_FILE_MISSING), [])
        path.rmdir()
        # Written again: nothing more is counted, and a later refusal is
        # told again.
        rec._write_file(TID)
        self.assertNotEqual(path.read_text(), before)
        self.assertEqual(rec.counts['file_write_failed'], 3)
        with mock.patch.object(f.wf, 'write_atomic_path',
                               lambda *a, **k: refused):
            rec._write_file(TID)
        self.assertEqual(len(told()), 2, env.lines)
        with mock.patch.object(f.wf, 'remove_path',
                               lambda *a, **k: refused):
            rec._remove_file(TID)
        self.assertEqual(rec.counts['file_remove_failed'], 1)
        self.assertTrue(path.exists())
        rec._remove_file(TID)
        self.assertEqual(rec.counts['file_remove_failed'], 1)
        self.assertFalse(path.exists())

    def test_a_facts_file_that_is_not_removed_is_told(self):
        # As for a write: a refused removal is counted and one log line
        # names the file and the reason. The line is written with the file
        # lock held and takes no lock of the recorder.
        env = _Env(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        rec.drain_once()
        path = env.facts_dir / f'{TID}.facts'
        held = []

        def log(line):
            held.append((rec._file_lock.locked(), rec._lock.locked()))
            env.lines.append(line)
        rec._log = log

        def told():
            return [line for line in env.lines
                    if str(path) in line and 'not removed' in line]
        refused = f.wf.Result(False, None, 'no-room')
        with mock.patch.object(f.wf, 'remove_path',
                               lambda *a, **k: refused):
            rec._remove_file(TID)
        self.assertEqual(rec.counts['file_remove_failed'], 1)
        self.assertEqual(len(told()), 1, env.lines)
        self.assertIn('(no-room)', told()[0])
        self.assertEqual(held, [(True, False)])

        def raises(*a, **k):
            raise PermissionError(13, 'no')
        with mock.patch.object(f.wf, 'remove_path', raises):
            rec._remove_file(TID)
        self.assertEqual(rec.counts['file_remove_failed'], 2)
        self.assertEqual(len(told()), 2, env.lines)
        self.assertIn('(PermissionError)', told()[1])
        self.assertTrue(path.exists())
        # Removed, or not there: nothing is counted and nothing is told.
        rec._remove_file(TID)
        rec._remove_file(TID)
        self.assertFalse(path.exists())
        self.assertEqual(rec.counts['file_remove_failed'], 2)
        self.assertEqual(len(told()), 2, env.lines)

    def test_render_keeps_values_to_one_word(self):
        facts = f.TicketFacts()
        facts.outcomes = ['Smooth', 'x\ny']
        text = f.render(facts, rev=3, position='STEP_4\nEVIL=1')
        names = [line.split('=', 1)[0] for line in text.splitlines()]
        self.assertEqual(names, list(f.FILE_NAMES))
        self.assertEqual(text.count('\n'), len(f.FILE_NAMES))

    def test_questions_are_recorded_by_key(self):
        env = _Env(self, notes_extra=(
            b'\n## Open Questions\n- [needs-human] Which store is used?\n'))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        rec.gate(TID, 'entry-gate', 1, 2, 'STEP_2_5', env.obs())
        rec.drain_once()
        notes = [n for n in env.notes_of() if n['fact'] == 'questions']
        self.assertEqual(len(notes), 1)
        self.assertEqual(notes[0]['value']['text'], 'Which store is used?')
        # A strike moves nothing in control (release is slice 4).
        env.write_notes('simple', b'\n## Open Questions\n'
                        b'- ~~[needs-human] Which store is used?~~ Redis\n')
        rec.reaped(TID, 'STEP_3_5', 3, env.obs())
        rec.drain_once()
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '1')
        self.assertEqual(len([n for n in env.notes_of()
                              if n['fact'] == 'questions']), 1)

    def test_a_pr_line_in_another_bracket_never_enters_after_redispatch(self):
        # M1, as slice 4a changed it: a worker of STEP_4 writes a pr-created
        # line; its reap does not take it, a later re-dispatch takes it as
        # a seen candidate only, and it is never verified (CONTROL_PRS).
        env = _Env(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        env.gated(rec)
        rec.drain_once()
        planted = [_line('META|pr-created|info|{"pr":66,"repo":"evil/x"}')]
        rec.reaped(TID, 'STEP_4', 2, env.obs(planted, step='STEP_4',
                                             bracket=planted))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['prs_seen'], [])
        rec.first_dispatch(TID, 3, env.obs(planted, whole=True))
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['prs_seen'], [('evil/x', 66)])
        self.assertEqual(rec.facts_of(TID)['prs_verified'], [])
        self.assertEqual(env.facts_file()['CONTROL_PRS'], '')

    def test_a_question_struck_before_the_gate_never_becomes_a_key(self):
        # S3: the appraisal writes a [needs-human] bullet and strikes it
        # before the entry gate; class and questions start at the gate.
        env = _Env(self, notes_extra=(
            b'\n## Open Questions\n- [needs-human] Which store is used?\n'))
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(whole=True))
        rec.reaped(TID, 'STEP_2', 1, env.obs())
        rec.drain_once()
        self.assertEqual(rec.facts_of(TID)['questions'], {})
        self.assertEqual(rec.facts_of(TID)['class'], '')
        env.write_notes('simple', b'\n## Open Questions\n'
                        b'- ~~[needs-human] Which store is used?~~ Redis\n')
        env.gated(rec)
        rec.drain_once()
        facts = rec.facts_of(TID)
        self.assertEqual(facts['questions'], {})
        self.assertEqual(facts['class'], 'simple')
        self.assertEqual(env.facts_file()['CONTROL_OPEN_UNRELEASED'], '0')

    def test_the_spawn_record_binds_the_plan_seen_at_the_spawn(self):
        # S4: the plan changes between the spawn and the append.
        env = _Env(self)
        rec = env.recorder()
        before = f.Recorder._plan_snapshot(rec, TID).content_id
        rec.spawned(TID, 'STEP_4', 3)
        (env.tdir / 'simple-fix.md').write_text('# Changed after the spawn\n')
        rec.drain_once()
        spawn = env.policies('phase-spawn')[0]
        self.assertEqual(spawn['content']['plan_id'], before)

    def test_intents_are_capped_while_the_ledger_does_not_open(self):
        # S6.
        env = _Env(self)
        rec = env.recorder()
        with mock.patch.object(f, 'PENDING_CAP', 3):
            for gen in range(1, 6):
                rec.spawned(TID, 'STEP_4', gen)
        self.assertEqual(rec.health()['dropped_intents'], 2)
        self.assertEqual(rec.health()['pending'], 3)

    def test_a_ticket_that_leaves_the_queue_unspawned_loses_its_file(self):
        # S8.
        env = _Env(self)
        rec = env.recorder()
        self.assertTrue(rec.ensure_file(TID))
        rec.forget(TID)
        rec.drain_once()
        self.assertIsNone(env.facts_file())
        self.assertEqual(rec.health()['tickets'], 0)
        # Not while a worker runs.
        rec.spawned(TID, 'STEP_1', 1)
        rec.forget(TID)
        rec.drain_once()
        self.assertIsNotNone(env.facts_file())

    def test_a_forget_before_a_newer_dispatch_keeps_the_file(self):
        # The race: cycle N writes the file, its preamble defers (forget
        # queued); cycle N+1 finds the file; the drain then must not
        # remove it while N+1's preamble runs.
        env = _Env(self)
        rec = env.recorder()
        self.assertTrue(rec.ensure_file(TID))
        rec.forget(TID)
        self.assertTrue(rec.ensure_file(TID))
        rec.drain_once()
        self.assertIsNotNone(env.facts_file())

    def test_plan_copies_held_in_queued_jobs_are_capped(self):
        env = _Env(self)
        rec = env.recorder()
        rec.first_dispatch(TID, 1, env.obs(
            [_line('META|autonomy|info|auto')], whole=True))
        with mock.patch.object(f, 'PLAN_MEMORY_CAP', 0):
            rec.gate(TID, 'entry-gate', 0, 2, 'STEP_2_5', env.obs())
            rec._open()
            rec._apply_all()
        self.assertEqual(rec.counts['plan_copies_not_kept'], 1)
        # The job reads the plan at append instead; the record is written.
        rec.drain_once()
        self.assertEqual(len(env.policies('plan-approval')), 1)
        self.assertEqual(rec._plan_held, 0)

    def test_long_values_drop_whole_entries(self):
        facts = f.TicketFacts()
        facts.prs_verified = [('owner/repo', 10000 + i) for i in range(60)]
        text = f.render(facts)
        value = dict(line.split('=', 1)
                     for line in text.splitlines())['CONTROL_PRS']
        self.assertLessEqual(len(value), f.FILE_VALUE_LIMIT)
        for item in value.split(','):
            self.assertRegex(item, r'^owner/repo:1\d{4}$')

    def test_threaded_mode_drains_by_itself(self):
        env = _Env(self)
        rec = f.Recorder(env.ledger_dir, env.pending, env.facts_dir,
                         repos_root=lambda tid: str(env.repos),
                         log=env.lines.append, interval=0.05)
        rec.start()
        self.addCleanup(rec.stop)
        rec.spawned(TID, 'STEP_1', 1)
        for _ in range(100):
            if rec.health()['appended']:
                break
            import time
            time.sleep(0.05)
        rec.stop()
        self.assertEqual(len(env.policies('phase-spawn')), 1)


if __name__ == '__main__':
    unittest.main()
