"""Content ids of the decision ledger (`fleetd/content_id.py`).

1. The bytes rules: the tick rule, the `simple-fix.md` exception, the
   section split, code fences, the Regression Risk text, the question
   bullets. A corpus of byte forms: CRLF, tabs, a non-breaking space,
   nested and numbered lists, a box in a fence, no final newline, an
   empty file.
2. `plan-v1`: exact but for the tick byte; which bytes are covered; a
   missing file against an empty one; links, FIFOs, names that are not
   text, files and plans over a limit; one read per file.
3. `risk-v1`, `question-v1`, `adr-v1`.
4. The types whose content is a fact from outside: no fetch function,
   no id; and there is no parameter for the facts.
5. Stored copies.

All ids, names and texts are made up.
"""
import contextlib
import hashlib
import io
import inspect
import os
import random
import re
import shutil
import stat
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

FLEET = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(FLEET))

from fleetd import content_id as cid  # noqa: E402
from fleetd import ledger_format as lf  # noqa: E402
from fleetd import worker_file as wf  # noqa: E402

TICKET = 'TST-1'
NBSP = b'\xc2\xa0'

NOTES = b'''# Working Notes - TST-1

## Status
**Current status:** Approve

## Complexity

**Score:** simple

## Open Questions

- [needs-human] Which colour is the button?
- [agent-resolvable] Is the file there?
- ~~[needs-human] An answered one~~

## Session Log

### 2026-01-01
- Workspace created.
'''

SIMPLE = b'''# Simple fix - TST-1

## Changes

1. Change the label.

## Completion Checklist

- [ ] The label reads "Save"
- [ ] The test passes
'''

TASKS = b'''## 1. Build

- [ ] 1.1 Add the field
- [ ] 1.2 Write the test
'''


def sha(data):
    return hashlib.sha256(data).hexdigest()


class Tree(unittest.TestCase):
    """A ticket directory and an openspec change directory."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='cid-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.ticket_dir = os.path.join(self.tmp, 'TST-1--label')
        self.change = os.path.join(self.tmp, 'change')
        os.mkdir(self.ticket_dir)
        os.mkdir(self.change)
        self.put(self.ticket_dir, 'notes.md', NOTES)
        self.put(self.ticket_dir, 'simple-fix.md', SIMPLE)
        self.put(self.change, 'tasks.md', TASKS)
        self.put(self.change, 'proposal.md', b'# Why\n\n- [ ] not a task\n')
        self.put(self.change, 'specs/label/spec.md', b'## ADDED\n')

    def put(self, base, name, data):
        path = os.path.join(base, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, 'wb') as handle:
            handle.write(data)
        return path

    def simple(self, ticket=TICKET):
        return cid.compute(ticket, 'plan-approval', 'plan-v1',
                           cid.PlanSources(self.ticket_dir, cid.PLAN_SIMPLE))

    def openspec(self, ticket=TICKET):
        return cid.compute(ticket, 'plan-approval', 'plan-v1',
                           cid.PlanSources(self.ticket_dir, cid.PLAN_OPENSPEC,
                                           self.change))

    def unreadable(self, found, part=''):
        self.assertFalse(found.ok)
        self.assertEqual(found.code, cid.CONTENT_UNREADABLE, found.detail)
        self.assertIn(part, found.detail)
        self.assertIsNone(found.content_id)
        self.assertIsNone(found.blobs)


class PlanNames(Tree):
    """The order of the files, their names as shown, and what is not a
    file."""

    def paths(self, found):
        self.assertTrue(found.ok, found.detail)
        return [entry['path'] for entry in found.content['files']]

    def test_the_order_is_by_the_bytes_of_the_whole_path(self):
        for name in ('a.md', 'a/z', 'a/b/c', 'a-b', 'a0', 'B.md',
                     '\u00e9.md', 'z\u00e9', 'zz'):
            self.put(self.change, name, b'x\n')
        paths = self.paths(self.openspec())
        self.assertEqual(paths, sorted(
            paths, key=lambda path: path.encode('utf-8')))
        self.assertLess(paths.index('a.md'), paths.index('a/z'))
        self.assertLess(paths.index('a-b'), paths.index('a.md'))
        self.assertLess(paths.index('a/z'), paths.index('a0'))
        self.assertLess(paths.index('B.md'), paths.index('a-b'))
        self.assertLess(paths.index('zz'), paths.index('\u00e9.md'))

    def test_a_capital_tasks_file_is_hashed_as_it_is(self):
        """The tick rule is for the file named exactly `tasks.md` at the
        top of the plan, and for no other."""
        ticked = b'- [x] 1.1 done\n'
        for name in ('Tasks.md', 'TASKS.md', 'specs/tasks.md', 'tasks.md.bak'):
            self.put(self.change, name, ticked)
        found = self.openspec()
        by_path = {f['path']: f for f in found.content['files']}
        for name in ('Tasks.md', 'TASKS.md', 'specs/tasks.md', 'tasks.md.bak'):
            with self.subTest(name=name):
                self.assertEqual(by_path[name]['sha256'], sha(ticked))
                self.assertFalse(by_path[name]['normalised'])
        self.assertTrue(by_path['tasks.md']['normalised'])
        before = found.content_id
        self.put(self.change, 'Tasks.md', b'- [ ] 1.1 done\n')
        self.assertNotEqual(self.openspec().content_id, before)

    def test_an_empty_directory_is_not_in_the_id(self):
        before = self.openspec()
        os.makedirs(os.path.join(self.change, 'specs', 'empty', 'deeper'))
        os.mkdir(os.path.join(self.change, 'also-empty'))
        after = self.openspec()
        self.assertEqual(after.content_id, before.content_id)
        self.assertEqual(after.display, before.display)

    def test_a_name_with_a_hidden_character_is_refused(self):
        hidden = ['\u0085', '\u009f', '\u0080', '\u00ad', '\u061c',
                  '\u180e', '\u200b', '\u200c', '\u200d', '\u200e',
                  '\u200f', '\u2028', '\u2029', '\u202a', '\u202e',
                  '\u2060', '\u2066', '\u2069', '\u206f', '\ufeff',
                  '\ufff9', '\u034f', '\ufe00', '\ufe0f', '\U000e0000',
                  '\U000e0041', '\U000e007f', '\U000e0100', '\U000e01ef']
        for mark in hidden:
            with self.subTest(mark=hex(ord(mark))):
                made = self.put(self.change, f'spec{mark}s.md', b'x\n')
                self.unreadable(self.openspec(), 'plan file: bad-name')
                os.unlink(made)
        os.mkdir(os.path.join(self.change, 'dir\u202e'))
        self.unreadable(self.openspec(), 'plan file: bad-name')

    def test_the_doc_lists_the_hidden_characters_the_code_refuses(self):
        """`docs/decision-ledger.md` names the refused code points one by
        one, and says which marks with no width are still read. Both
        halves are held to the code here."""
        doc = (Path(__file__).resolve().parents[2] / 'docs'
               / 'decision-ledger.md').read_text(encoding='utf-8')
        doc = ' '.join(doc.split())
        self.assertIn('`bad-name`', doc)
        listed = doc.split('this fixed list:', 1)
        self.assertEqual(len(listed), 2, 'the doc has no fixed list')
        listed = listed[1].split('(`bad-name`', 1)[0]
        named = set(range(0x80, 0xa0)) | {0xad}   # "C1", "a soft hyphen"
        for first, last in re.findall(
                r'U\+([0-9A-F]{4,6})(?: to U\+([0-9A-F]{4,6}))?', listed):
            named |= set(range(int(first, 16), int(last or first, 16) + 1))
        refused = {code for code in range(0x80, 0x110000)
                   if not 0xd800 <= code <= 0xdfff
                   and cid._NAME_HIDDEN.search(chr(code))}
        self.assertEqual(sorted(named), sorted(refused))
        # What the doc says is read: no width, and not on the list.
        accepted = doc.split('is not on the list and is read:', 1)
        self.assertEqual(len(accepted), 2, 'the doc names no accepted mark')
        accepted = accepted[1].split('.', 1)[0]
        marks = []
        for first, last in re.findall(
                r'U\+([0-9A-F]{4,6})(?: to U\+([0-9A-F]{4,6}))?', accepted):
            marks += [int(first, 16), int(last or first, 16)]
        self.assertIn(0x115f, marks)
        self.assertIn(0x3164, marks)
        for code in marks:
            self.assertNotIn(code, refused)
            made = self.put(self.change, f'spec{chr(code)}s.md', b'x\n')
            found = self.openspec()
            self.assertTrue(found.ok, (hex(code), found.detail))
            os.unlink(made)

    def test_a_name_that_is_plain_text_in_another_script_is_read(self):
        for name in ('\u00e9t\u00e9.md', '\u8a2d\u8a08.md', 'a b.md',
                     'a\u00a0b.md', "it's.md", 'a=b ===.md'):
            self.put(self.change, name, b'x\n')
        found = self.openspec()
        self.assertTrue(found.ok, found.detail)
        self.assertIn(b"=== plan file 'a b.md' bytes=2 ", found.display)
        self.assertIn(b"=== plan file 'a=b ===.md' bytes=2 ", found.display)
        self.assertIn(b'=== plan file "it\'s.md" bytes=2 ', found.display)
        self.assertIn(b"=== plan file 'a\\xa0b.md' bytes=2 ", found.display)

    def test_a_file_with_a_second_hard_link_is_read_with_a_warning(self):
        """The same as `worker_file.read_one_shot`: one stderr line, and
        the read goes on. The other name may be outside the plan."""
        outside = self.put(self.tmp, 'outside.md', b'# Elsewhere\n')
        os.link(outside, os.path.join(self.change, 'linked.md'))
        os.link(os.path.join(self.ticket_dir, 'simple-fix.md'),
                os.path.join(self.tmp, 'second-name.md'))
        wf._warned.clear()
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            found = self.openspec()
            simple = self.simple()
        self.assertTrue(found.ok, found.detail)
        self.assertTrue(simple.ok, simple.detail)
        by_path = {f['path']: f for f in found.content['files']}
        self.assertEqual(by_path['linked.md']['sha256'],
                         sha(b'# Elsewhere\n'))
        lines = stderr.getvalue().splitlines()
        self.assertEqual(lines, [
            'fleetd: warning: plan file linked.md has a second hard link; '
            'the read goes on',
            'fleetd: warning: plan file simple-fix.md has a second hard '
            'link; the read goes on'])
        with contextlib.redirect_stderr(stderr):
            self.openspec()
        self.assertEqual(len(stderr.getvalue().splitlines()), 2)


# ── 1. The bytes rules ──────────────────────────────────────────────────────

class TickRule(unittest.TestCase):
    CASES = [
        # (name, bytes, the same bytes after the rule)
        ('dash', b'- [x] a\n', b'- [ ] a\n'),
        ('capital', b'- [X] a\n', b'- [ ] a\n'),
        ('star', b'* [x] a\n', b'* [ ] a\n'),
        ('plus', b'+ [x] a\n', b'+ [ ] a\n'),
        ('number dot', b'1. [x] a\n', b'1. [ ] a\n'),
        ('number bracket', b'1) [x] a\n', b'1) [ ] a\n'),
        ('long number', b'12) [X] a\n', b'12) [ ] a\n'),
        ('nested', b'- a\n  - [x] b\n    - [X] c\n',
         b'- a\n  - [ ] b\n    - [ ] c\n'),
        ('tab indent', b'\t- [x] a\n', b'\t- [ ] a\n'),
        ('tab after the bullet', b'-\t[x] a\n', b'-\t[ ] a\n'),
        ('two spaces', b'-  [x] a\n', b'-  [ ] a\n'),
        ('CRLF', b'- [x] a\r\n- [X] b\r\n', b'- [ ] a\r\n- [ ] b\r\n'),
        ('no final newline', b'- [x] a', b'- [ ] a'),
        ('only the first box', b'- [x] [x]\n', b'- [ ] [x]\n'),
        ('open box', b'- [ ] a\n', b'- [ ] a\n'),
        ('empty', b'', b''),
        ('only newlines', b'\n\n', b'\n\n'),
        ('non-breaking space', b'-' + NBSP + b'[x] a\n',
         b'-' + NBSP + b'[x] a\n'),
        ('vertical tab', b'-\x0b[x] a\n', b'-\x0b[x] a\n'),
        ('form feed', b'-\x0c[x] a\n', b'-\x0c[x] a\n'),
        ('lettered', b'a. [x] a\nb) [X] b\n', b'a. [x] a\nb) [X] b\n'),
        ('roman', b'iv. [x] a\n', b'iv. [x] a\n'),
        ('no space', b'-[x] a\n', b'-[x] a\n'),
        ('not a list', b'a - [x] b\n', b'a - [x] b\n'),
        ('quote', b'> - [x] a\n', b'> - [x] a\n'),
        ('other letter', b'- [y] a\n', b'- [y] a\n'),
        ('two letters', b'- [xx] a\n', b'- [xx] a\n'),
        ('half a box', b'- [x a\n', b'- [x a\n'),
        ('CR only is one line', b'a\r- [x] b\n', b'a\r- [x] b\n'),
        ('fence', b'```\n- [x] a\n```\n- [x] b\n',
         b'```\n- [x] a\n```\n- [ ] b\n'),
        ('tilde fence', b'~~~\n- [x] a\n~~~\n- [x] b\n',
         b'~~~\n- [x] a\n~~~\n- [ ] b\n'),
        ('fence with a language', b'```md\n- [x] a\n```\n', b'```md\n- [x] a\n```\n'),
        ('indented fence', b'   ```\n- [x] a\n   ```\n- [x] b\n',
         b'   ```\n- [x] a\n   ```\n- [ ] b\n'),
        ('four spaces is no fence', b'    ```\n- [x] a\n',
         b'    ```\n- [ ] a\n'),
        ('a longer fence needs a longer end',
         b'````\n- [x] a\n```\n- [x] b\n````\n- [x] c\n',
         b'````\n- [x] a\n```\n- [x] b\n````\n- [ ] c\n'),
        ('the other character does not close',
         b'```\n- [x] a\n~~~\n- [x] b\n', b'```\n- [x] a\n~~~\n- [x] b\n'),
        ('a fence never closed', b'- [x] a\n```\n- [x] b\n',
         b'- [ ] a\n```\n- [x] b\n'),
        ('text after the marks does not close',
         b'```\n- [x] a\n``` no\n- [x] b\n```\n- [x] c\n',
         b'```\n- [x] a\n``` no\n- [x] b\n```\n- [ ] c\n'),
        ('two marks are no fence', b'``\n- [x] a\n~~\n- [x] b\n',
         b'``\n- [ ] a\n~~\n- [ ] b\n'),
        ('CRLF fence', b'```\r\n- [x] a\r\n```\r\n- [x] b\r\n',
         b'```\r\n- [x] a\r\n```\r\n- [ ] b\r\n'),
        ('bytes that are not UTF-8', b'- [x] \xff\xfe\n', b'- [ ] \xff\xfe\n'),
        ('a NUL byte', b'- [x] \x00\n', b'- [ ] \x00\n'),
    ]

    def test_the_corpus(self):
        for name, data, want in self.CASES:
            with self.subTest(name=name):
                self.assertEqual(cid.normalise_ticks(data), want)

    def test_twice_is_once(self):
        for name, data, _ in self.CASES:
            with self.subTest(name=name):
                once = cid.normalise_ticks(data)
                self.assertEqual(cid.normalise_ticks(once), once)

    def test_it_changes_one_byte_class_and_no_length(self):
        # Random lines of the bytes the rule looks at. Whatever comes
        # in, the result has the same length and differs only where an
        # `x` or `X` became a space.
        rng = random.Random(8)
        alphabet = [b'-', b'*', b'+', b'1', b'.', b')', b' ', b'\t', b'[',
                    b']', b'x', b'X', b'\n', b'\r', b'`', b'~', b'a', NBSP,
                    b'\x0b', b'#']
        for _ in range(3000):
            data = b''.join(rng.choice(alphabet)
                            for _ in range(rng.randint(0, 40)))
            out = cid.normalise_ticks(data)
            self.assertEqual(len(out), len(data), data)
            for before, after in zip(data, out):
                if before != after:
                    self.assertIn(before, b'xX', data)
                    self.assertEqual(after, 0x20, data)

    def test_the_rule_cannot_carry_text(self):
        # Two files that differ in any byte other than a tick byte of a
        # list item still differ after the rule.
        a = b'- [x] ship it\n'
        for index in range(len(a)):
            if index == 3:
                continue
            b = a[:index] + bytes([a[index] ^ 1]) + a[index + 1:]
            with self.subTest(index=index):
                self.assertNotEqual(cid.normalise_ticks(a),
                                    cid.normalise_ticks(b))


class SimpleFixException(unittest.TestCase):
    def test_only_the_checklist_section(self):
        data = (b'## Changes\n- [x] outside\n## Completion Checklist\n'
                b'- [x] inside\n  - [X] nested\n## After\n- [x] outside\n')
        out, applied = cid.simple_fix_checklist_exception(data)
        self.assertTrue(applied)
        self.assertEqual(out, (
            b'## Changes\n- [x] outside\n## Completion Checklist\n'
            b'- [ ] inside\n  - [ ] nested\n## After\n- [x] outside\n'))

    def test_applied_without_a_tick(self):
        data = b'## Completion Checklist\n- [ ] a\n'
        self.assertEqual(cid.simple_fix_checklist_exception(data),
                         (data, True))

    def test_the_last_section_with_no_final_newline(self):
        out, applied = cid.simple_fix_checklist_exception(
            b'## Completion Checklist\n- [x] a')
        self.assertEqual((out, applied),
                         (b'## Completion Checklist\n- [ ] a', True))

    def test_a_fence_inside_the_section_is_left(self):
        data = b'## Completion Checklist\n```\n- [x] a\n```\n- [x] b\n'
        out, applied = cid.simple_fix_checklist_exception(data)
        self.assertEqual(out, (b'## Completion Checklist\n```\n- [x] a\n```\n'
                               b'- [ ] b\n'))
        self.assertTrue(applied)

    def test_not_applied(self):
        cases = {
            'no such section': b'## Changes\n- [x] a\n',
            'the section twice': (b'## Completion Checklist\n- [x] a\n'
                                  b'## Completion Checklist\n- [x] b\n'),
            'the heading in a fence': (b'```\n## Completion Checklist\n'
                                       b'- [x] a\n```\n'),
            'another level': b'### Completion Checklist\n- [x] a\n',
            'another name': b'## Completion Checklist 2\n- [x] a\n',
            'lower case': b'## completion checklist\n- [x] a\n',
            'CRLF heading': b'## Completion Checklist\r\n- [x] a\r\n',
            'a fence opened before it': (b'```\ntext\n'
                                         b'## Completion Checklist\n- [x] a\n'),
            'empty': b'',
        }
        for name, data in cases.items():
            with self.subTest(name=name):
                self.assertEqual(cid.simple_fix_checklist_exception(data),
                                 (data, False))

    def test_trailing_spaces_after_the_heading(self):
        out, applied = cid.simple_fix_checklist_exception(
            b'## Completion Checklist \t\n- [x] a\n')
        self.assertTrue(applied)
        self.assertIn(b'- [ ] a', out)

    def test_the_length_never_changes(self):
        rng = random.Random(4)
        pieces = [b'## Completion Checklist\n', b'## Other\n', b'- [x] a\n',
                  b'```\n', b'text\n', b'  1) [X] b\n', b'## Third\n']
        for _ in range(500):
            data = b''.join(rng.choice(pieces)
                            for _ in range(rng.randint(0, 9)))
            out, _ = cid.simple_fix_checklist_exception(data)
            self.assertEqual(len(out), len(data))


class Sections(unittest.TestCase):
    def test_names_and_bytes(self):
        found = cid.split_sections(NOTES)
        self.assertTrue(found.ok)
        self.assertEqual(found.preamble, b'# Working Notes - TST-1\n\n')
        self.assertEqual([name for name, _ in found.sections],
                         ['Status', 'Complexity', 'Open Questions',
                          'Session Log'])
        self.assertEqual(dict(found.sections)['Status'],
                         b'## Status\n**Current status:** Approve\n\n')

    def test_the_parts_joined_are_the_file(self):
        rng = random.Random(2)
        pieces = [b'## A\n', b'## B \n', b'text\n', b'```\n', b'\n', b'### c\n',
                  b'## C', b'\r\n', b'x']
        seen = 0
        for _ in range(2000):
            data = b''.join(rng.choice(pieces)
                            for _ in range(rng.randint(0, 8)))
            found = cid.split_sections(data)
            if found.ok:
                seen += 1
                self.assertEqual(found.preamble + b''.join(
                    body for _, body in found.sections), data)
        self.assertGreater(seen, 200)

    def test_what_is_a_heading(self):
        self.assertEqual(cid.split_sections(
            b'##A\n### B\n ## C\n# D\n##\n#### E\n').sections, [])
        self.assertEqual(
            [n for n, _ in cid.split_sections(b'## A \t\n## B').sections],
            ['A', 'B'])

    def test_refusals(self):
        cases = {
            'duplicate-heading': b'## A\nx\n## A\ny\n',
            'fenced-heading': b'## A\n```\n## B\n```\n',
            'heading-not-text': b'## \xff\n',
        }
        for error, data in cases.items():
            with self.subTest(error=error):
                found = cid.split_sections(data)
                self.assertFalse(found.ok)
                self.assertEqual(found.error, error)
        for data in (b'## \r\n', b'## \n', b'##  \t\n', b'## A\x1bB\n',
                     b'## A\x7f\n'):
            with self.subTest(data=data):
                self.assertEqual(cid.split_sections(data).error,
                                 'heading-not-text')
        found = cid.split_sections(b'## A\r\n')
        self.assertEqual((found.ok, found.error),
                         (False, 'crlf-line-endings'))

    def test_a_heading_after_an_open_fence_is_refused(self):
        self.assertEqual(cid.split_sections(b'```\n## A\n').error,
                         'fenced-heading')

    def test_duplicate_differs_by_trailing_space_only(self):
        self.assertEqual(cid.split_sections(b'## A\n## A  \n').error,
                         'duplicate-heading')


class RiskText(unittest.TestCase):
    def text(self, notes):
        return cid.risk_text(notes.encode('utf-8'))

    def test_the_section_is_its_exact_bytes(self):
        section = ('## ⚠️ Regression Risk\n\n**Status:** UNACKNOWLEDGED\n'
                   '  two   words\t here \n### deeper\nkept\n\n')
        self.assertEqual(
            self.text('## Other\nno\n' + section + '## Next\nno\n'),
            (section.encode('utf-8'), ''))

    def test_nothing_is_left_out_or_collapsed(self):
        base = '## Regression Risk\n**Status:** UNACKNOWLEDGED\na b\n'
        seen = {self.text(base)[0]}
        for other in (
                base.replace('UNACKNOWLEDGED', 'ACKNOWLEDGED'),
                base.replace('a b', 'a  b'), base.replace('a b', 'a\tb'),
                base.replace('a b', 'a\x0bb'), base.replace('a b', 'a\x0cb'),
                base.replace('a b\n', 'a b \n'),
                base.replace('a b\n', 'a b\r\n'),
                base.replace('a b\n', 'a b\n\n'),
                base.replace('a b\n', 'a b'),
                base.replace('## Regression Risk', '## Regression risk'),
                base.replace('## Regression Risk', '## Regression Risk '),
                base.replace('## Regression Risk', ' ## Regression Risk'),
                base.replace('## Regression Risk', '### Regression Risk')):
            with self.subTest(other=other):
                text, error = self.text(other)
                self.assertEqual(error, '')
                self.assertEqual(text, other.encode('utf-8'))
                self.assertNotIn(text, seen)
                seen.add(text)

    def test_the_end_is_a_heading_of_the_same_or_a_higher_level(self):
        text, _ = self.text('### Regression Risk\na\n#### sub\nb\n### x\nno\n')
        self.assertEqual(text, b'### Regression Risk\na\n#### sub\nb\n')
        text, _ = self.text('### Regression Risk\na\n## up\nno\n')
        self.assertEqual(text, b'### Regression Risk\na\n')
        text, _ = self.text('## Regression Risk\na\n# top\nstays\n')
        self.assertEqual(text, b'## Regression Risk\na\n# top\nstays\n')

    def test_to_the_end_of_the_file(self):
        self.assertEqual(self.text('## Regression Risk\r\na\r\nb'),
                         (b'## Regression Risk\r\na\r\nb', ''))
        self.assertEqual(self.text('## Regression Risk'),
                         (b'## Regression Risk', ''))

    def test_an_empty_section_is_a_text(self):
        self.assertEqual(self.text('## Regression Risk\n\n## Next\n'),
                         (b'## Regression Risk\n\n', ''))

    def test_more_than_one_section_is_refused(self):
        for notes in ('## Regression Risk\na\n## REGRESSION RISK two\nb\n',
                      '## Regression Risk\na\n### the regression risk\nb\n',
                      '### Regression Risk\na\n## x\n## Regression risk\n',
                      '## Regression Risk\n## Regression Risk\n'):
            with self.subTest(notes=notes):
                self.assertEqual(self.text(notes),
                                 (None, 'more-than-one-section'))

    def test_the_words_in_a_line_that_is_not_a_heading(self):
        notes = '## Regression Risk\nthe regression risk is low\n'
        self.assertEqual(self.text(notes), (notes.encode('utf-8'), ''))

    def test_no_section_and_a_nul_byte(self):
        self.assertEqual(self.text('## Other\na\n'), (None, 'no-section'))
        self.assertEqual(self.text(''), (None, 'no-section'))
        self.assertEqual(self.text('## Regression Risk\na\x00b\n'),
                         (None, 'nul-byte'))

    def test_not_a_heading(self):
        self.assertEqual(self.text('##Regression Risk\na\n')[1],
                         'no-section')
        self.assertEqual(self.text('    ## Regression Risk\na\n')[1],
                         'no-section')
        self.assertEqual(self.text('# Regression Risk\na\n')[1],
                         'no-section')


class Questions(unittest.TestCase):
    def test_only_open_needs_human_bullets(self):
        section = dict(cid.split_sections(NOTES).sections)['Open Questions']
        found = cid.open_questions(section)
        line = b'- [needs-human] Which colour is the button?'
        self.assertEqual(found, [(sha(line), line)])

    def test_the_line_is_taken_as_it_is(self):
        found = cid.open_questions(b'- [needs-human] a \r\n- [needs-human] a\n'
                                   b' - [needs-human] indented\n')
        self.assertEqual([line for _, line in found],
                         [b'- [needs-human] a \r', b'- [needs-human] a'])


# ── 2. plan-v1 ──────────────────────────────────────────────────────────────

class PlanRecord(Tree):
    def test_a_simple_plan(self):
        found = self.simple()
        self.assertTrue(found.ok, found.detail)
        self.assertEqual((found.ticket, found.type, found.scheme),
                         (TICKET, 'plan-approval', 'plan-v1'))
        parts = cid.split_sections(NOTES)
        covered = [('', parts.preamble)] + parts.sections[:3]
        self.assertEqual(parts.sections[3][0], 'Session Log')
        self.assertEqual(found.content, {
            'files': [{'path': 'simple-fix.md', 'size': len(SIMPLE),
                       'sha256': sha(SIMPLE), 'normalised': True}],
            'notes': [{'section': name, 'sha256': sha(body)}
                      for name, body in covered] + [
                {'section': 'Session Log', 'excluded': True, 'index': 4,
                 'heading_sha256': sha(b'## Session Log')}],
            'ticket_body': None,
        })
        self.assertEqual(found.content_id, lf.content_id(
            TICKET, 'plan-approval', 'plan-v1', found.content))

    def test_an_openspec_plan(self):
        found = self.openspec()
        self.assertTrue(found.ok, found.detail)
        self.assertEqual(
            [(f['path'], f['normalised']) for f in found.content['files']],
            [('proposal.md', False), ('specs/label/spec.md', False),
             ('tasks.md', True)])
        self.assertEqual(found.content['files'][2]['sha256'], sha(TASKS))

    def test_every_hashed_byte_has_a_stored_copy(self):
        for found in (self.simple(), self.openspec()):
            named = ([f['sha256'] for f in found.content['files']]
                     + [n.get('sha256') or n['heading_sha256']
                        for n in found.content['notes']]
                     + [found.snapshot['sha256']])
            self.assertEqual(sorted(found.blobs), sorted(set(named)))
            for name, data in found.blobs.items():
                self.assertEqual(sha(data), name)

    def test_the_display_is_built_from_the_stored_copies(self):
        found = self.openspec()
        self.assertEqual(found.snapshot, {'sha256': sha(found.display),
                                          'size': len(found.display)})
        for entry in found.content['files']:
            data = found.blobs[entry['sha256']]
            header = (f"=== plan file {entry['path']!r} bytes={len(data)} "
                      f"sha256={entry['sha256']} ===\n").encode()
            self.assertIn(header + data, found.display)
        self.assertNotIn(b'Workspace created', found.display)
        self.assertIn(
            b"=== notes.md section 'Session Log' at place 4, text left "
            b'out, heading line bytes=14 sha256='
            + sha(b'## Session Log').encode() + b' ===\n## Session Log\n',
            found.display)

    def test_the_ticket_is_in_the_id(self):
        self.assertNotEqual(self.simple().content_id,
                            self.simple('TST-2').content_id)
        self.assertEqual(self.simple().content, self.simple('TST-2').content)

    def test_the_same_bytes_give_the_same_id(self):
        self.assertEqual(self.openspec().content_id,
                         self.openspec().content_id)

    def test_the_plan_kind_changes_the_id(self):
        self.assertNotEqual(self.simple().content_id,
                            self.openspec().content_id)


class PlanExact(Tree):
    """One changed byte changes the id, but for the tick byte."""

    def changed(self, compute, base, name, data):
        before = compute().content_id
        self.put(base, name, data)
        after = compute()
        self.assertTrue(after.ok, after.detail)
        return before != after.content_id

    def test_one_appended_byte(self):
        cases = [(self.simple, self.ticket_dir, 'simple-fix.md', SIMPLE),
                 (self.openspec, self.change, 'tasks.md', TASKS),
                 (self.openspec, self.change, 'proposal.md', b'# Why\n'),
                 (self.openspec, self.change, 'specs/label/spec.md', b'x')]
        for compute, base, name, data in cases:
            for extra in (b'\n', b' ', b'x', b'\x00'):
                with self.subTest(name=name, extra=extra):
                    self.put(base, name, data)
                    self.assertTrue(self.changed(compute, base, name,
                                                 data + extra))

    def test_t59_an_amendment_block_changes_the_id(self):
        block = b'\n## Amendment #1\n\nUse a darker colour.\n'
        self.assertTrue(self.changed(self.simple, self.ticket_dir,
                                     'simple-fix.md', SIMPLE + block))
        self.assertTrue(self.changed(self.openspec, self.change, 'tasks.md',
                                     TASKS + block))

    def test_a_ticked_task_keeps_the_id(self):
        self.assertFalse(self.changed(
            self.openspec, self.change, 'tasks.md',
            TASKS.replace(b'- [ ] 1.1', b'- [x] 1.1')))
        self.assertFalse(self.changed(
            self.simple, self.ticket_dir, 'simple-fix.md',
            SIMPLE.replace(b'- [ ] The label', b'- [X] The label')))

    def test_a_tick_anywhere_else_changes_the_id(self):
        boxed = SIMPLE.replace(b'1. Change the label.',
                               b'- [ ] Change the label.')
        self.put(self.ticket_dir, 'simple-fix.md', boxed)
        self.assertTrue(self.changed(
            self.simple, self.ticket_dir, 'simple-fix.md',
            boxed.replace(b'- [ ] Change', b'- [x] Change')),
            'a section of simple-fix.md that is not the checklist')
        self.assertTrue(self.changed(
            self.openspec, self.change, 'proposal.md',
            b'# Why\n\n- [x] not a task\n'), 'another file of the plan')
        fenced = TASKS + b'```\n- [ ] in a fence\n```\n'
        self.put(self.change, 'tasks.md', fenced)
        self.assertTrue(self.changed(
            self.openspec, self.change, 'tasks.md',
            fenced.replace(b'- [ ] in a fence', b'- [x] in a fence')),
            'a fence in tasks.md')
        self.put(self.change, 'specs/label/tasks.md', TASKS)
        self.assertTrue(self.changed(
            self.openspec, self.change, 'specs/label/tasks.md',
            TASKS.replace(b'- [ ] 1.1', b'- [x] 1.1')),
            'a tasks.md that is not the plan\'s own')

    def test_a_tick_in_a_notes_section_changes_the_id(self):
        notes = NOTES.replace(b'**Score:** simple', b'- [ ] scored')
        self.put(self.ticket_dir, 'notes.md', notes)
        self.assertTrue(self.changed(
            self.simple, self.ticket_dir, 'notes.md',
            notes.replace(b'- [ ] scored', b'- [x] scored')))

    def test_a_simple_plan_file_in_an_openspec_plan_is_raw(self):
        self.put(self.change, 'simple-fix.md', SIMPLE)
        self.assertTrue(self.changed(
            self.openspec, self.change, 'simple-fix.md',
            SIMPLE.replace(b'- [ ] The label', b'- [x] The label')))


class PlanNotes(Tree):
    def test_every_covered_section_counts(self):
        base = self.simple().content_id
        for old, new in ((b'Working Notes', b'Working notes'),
                         (b'**Current status:** Approve', b'**Current '
                          b'status:** Ready'),
                         (b'**Score:** simple', b'**Score:** complex'),
                         (b'Which colour', b'What colour')):
            with self.subTest(old=old):
                self.put(self.ticket_dir, 'notes.md', NOTES.replace(old, new))
                self.assertNotEqual(self.simple().content_id, base)

    def test_a_new_section_counts(self):
        base = self.simple().content_id
        self.put(self.ticket_dir, 'notes.md', NOTES.replace(
            b'## Session Log', b'## Blast Radius\n\nnone\n\n## Session Log'))
        self.assertNotEqual(self.simple().content_id, base)

    def test_the_order_of_sections_counts(self):
        parts = cid.split_sections(NOTES)
        bodies = dict(parts.sections)
        swapped = (parts.preamble + bodies['Complexity'] + bodies['Status']
                   + bodies['Open Questions'] + bodies['Session Log'])
        base = self.simple().content_id
        self.put(self.ticket_dir, 'notes.md', swapped)
        self.assertNotEqual(self.simple().content_id, base)

    def test_the_text_of_the_two_named_sections_does_not_count(self):
        review = (b'\n## Review Notes\n\n<!-- REVIEW-NOTES pr=7 -->\n'
                  b'### PR #7\n- #1 note\n<!-- /REVIEW-NOTES pr=7 -->\n')
        self.put(self.ticket_dir, 'notes.md', NOTES + review)
        base = self.simple().content_id
        more = (b'\n### 2026-01-02 - committed\n- Pushed\n'
                b'**Status:** x\n- [needs-human] not a question here\n'
                b'```\ncode\n```\n')
        for notes in (NOTES + more + review,
                      NOTES + review + b'### PR #8\n- #2 note\n',
                      NOTES + more + review + more):
            with self.subTest(notes=notes[-40:]):
                self.put(self.ticket_dir, 'notes.md', notes)
                found = self.simple()
                self.assertTrue(found.ok, found.detail)
                self.assertEqual(found.content_id, base)
                self.assertNotIn(b'Pushed', found.display)
                self.assertNotIn(b'#2 note', found.display)

    def test_where_a_named_section_is_and_its_heading_line_count(self):
        """The text of `Session Log` and `Review Notes` is not approved.
        That the section is there, at which place, and the bytes of its
        heading line are."""
        log = b'## Session Log\n\n### 2026-01-01\n- Workspace created.\n'
        self.assertTrue(NOTES.endswith(log))
        head = NOTES[:-len(log)]
        questions = head[head.index(b'## Open Questions'):]
        review = b'\n## Review Notes\n\n- note\n'
        seen = {}
        cases = {
            'as it is': NOTES,
            'section added at the end': NOTES + review,
            'section removed': head,
            'moved before another section': (
                head[:-len(questions)] + log + b'\n' + questions),
            'heading with a space at the end': NOTES.replace(
                b'## Session Log\n', b'## Session Log \n'),
            'heading with a tab at the end': NOTES.replace(
                b'## Session Log\n', b'## Session Log\t\n'),
            'two named sections in the other order': (
                head + review[1:] + b'\n' + log),
            'two named sections': NOTES + review,
        }
        for name, notes in cases.items():
            with self.subTest(name=name):
                self.put(self.ticket_dir, 'notes.md', notes)
                found = self.simple()
                self.assertTrue(found.ok, found.detail)
                seen[name] = found.content_id
        self.assertEqual(seen['two named sections'],
                         seen['section added at the end'])
        del seen['two named sections']
        self.assertEqual(len(set(seen.values())), len(seen), seen)

    def test_a_name_that_is_only_like_a_named_section_is_covered(self):
        """`## session log`, `## Session Log Extra` and `##\tSession Log`
        are not the section the rule leaves out: their text counts."""
        for heading in (b'## session log', b'## Session Log Extra',
                        b'## SESSION LOG', b'## Review notes',
                        b'##\tSession Log', b'### Session Log',
                        b' ## Session Log'):
            with self.subTest(heading=heading):
                notes = NOTES.replace(b'## Session Log', heading)
                self.put(self.ticket_dir, 'notes.md', notes)
                before = self.simple()
                self.assertTrue(before.ok, before.detail)
                self.assertFalse(any(
                    n.get('excluded') for n in before.content['notes']))
                self.assertIn(b'Workspace created', before.display)
                self.put(self.ticket_dir, 'notes.md', notes + b'- more\n')
                self.assertNotEqual(self.simple().content_id,
                                    before.content_id)

    def test_heading_like_lines_inside_a_named_section_are_not_refused(self):
        """Real session logs hold `### ` lines, fences and `**Key:**`
        lines. None of them is a refusal and none changes the id."""
        base = self.simple().content_id
        inside = (b'### 2026-01-02\n#### deeper\n   ## indented\n'
                  b'##\tnot a section\n**Status:** x\n# top\n'
                  b'```\ncode\n```\n')
        self.put(self.ticket_dir, 'notes.md', NOTES + inside)
        found = self.simple()
        self.assertTrue(found.ok, found.detail)
        self.assertEqual(found.content_id, base)

    def test_a_tab_heading_after_a_named_section_is_that_sections_text(self):
        # Stated in docs/decision-ledger.md: `##<TAB>` starts no section,
        # so under `## Session Log` its text is not hashed and not shown.
        seen = []
        for steps in (b'A', b'B'):
            self.put(self.ticket_dir, 'notes.md',
                     b'## Session Log\nx\n##\tPlan\n' + steps + b'\n')
            found = self.simple()
            self.assertTrue(found.ok, found.detail)
            self.assertEqual([n['section'] for n in found.content['notes']],
                             ['', 'Session Log'])
            self.assertNotIn(b'##\tPlan', found.display)
            seen.append(found.content_id)
        self.assertEqual(seen[0], seen[1])

    def test_crlf_line_endings(self):
        # Stated in docs/decision-ledger.md, "Line endings".
        self.put(self.ticket_dir, 'notes.md', NOTES.replace(b'\n', b'\r\n'))
        self.unreadable(self.simple(), 'crlf-line-endings')
        self.unreadable(self.openspec(), 'crlf-line-endings')
        # Only a name that is text but for the one carriage return at its
        # end has the reason of its own.
        for data, error in ((b'## A\r\n', 'crlf-line-endings'),
                            (b'## A \t\r\n', 'crlf-line-endings'),
                            (b'## A\r \n', 'crlf-line-endings'),
                            (b'## \r\n', 'heading-not-text'),
                            (b'## A\rB\r\n', 'heading-not-text'),
                            (b'## A\r\r\n', 'heading-not-text'),
                            (b'## \xff\r\n', 'heading-not-text'),
                            (b'## A\x01\r\n', 'heading-not-text')):
            with self.subTest(data=data):
                self.assertEqual(cid.split_sections(data).error, error)
        data = b'## Completion Checklist\r\n- [x] a\r\n'
        self.assertEqual(cid.simple_fix_checklist_exception(data),
                         (data, False))

    def test_an_append_lands_in_the_last_section_whatever_it_is(self):
        # The pipeline's writers append at the end of notes.md. When the
        # last section is a covered one, the append changes the id.
        notes = NOTES + b'\n## Verification Readiness\n\nscore 4\n'
        self.put(self.ticket_dir, 'notes.md', notes)
        base = self.simple().content_id
        self.put(self.ticket_dir, 'notes.md',
                 notes + b'\n### 2026-01-02 - committed\n- Pushed\n')
        self.assertNotEqual(self.simple().content_id, base)

    def test_a_missing_file_is_not_an_empty_file(self):
        os.unlink(os.path.join(self.ticket_dir, 'notes.md'))
        missing = self.simple()
        self.assertTrue(missing.ok, missing.detail)
        self.assertEqual(missing.content['notes'],
                         [{'section': '', 'missing': True}])
        self.assertIn(b'=== notes.md: missing ===\n', missing.display)
        self.put(self.ticket_dir, 'notes.md', b'')
        empty = self.simple()
        self.assertEqual(empty.content['notes'],
                         [{'section': '', 'sha256': sha(b'')}])
        self.assertNotEqual(missing.content_id, empty.content_id)

    def test_an_empty_section_is_not_a_missing_section(self):
        self.put(self.ticket_dir, 'notes.md', b'## Complexity\n## A\n')
        with_empty = self.simple()
        self.put(self.ticket_dir, 'notes.md', b'## A\n')
        without = self.simple()
        self.assertNotEqual(with_empty.content_id, without.content_id)

    def test_a_heading_twice_or_in_a_fence_is_unreadable(self):
        cases = {
            'duplicate-heading': NOTES + b'\n## Complexity\n\nsimple\n',
            'fenced-heading': NOTES + b'\n```\n## Open Questions\n\nNone\n```\n',
            'heading-not-text': NOTES + b'\n## A\x01\n',
            'crlf-line-endings': NOTES + b'\n## A\r\n',
        }
        for error, notes in cases.items():
            with self.subTest(error=error):
                self.put(self.ticket_dir, 'notes.md', notes)
                self.unreadable(self.simple(), error)
                self.unreadable(self.openspec(), error)

    def test_a_fenced_heading_inside_an_uncovered_section_is_refused(self):
        # A reader that does not know fences would take this for the
        # real section, and the Session Log is not hashed.
        self.put(self.ticket_dir, 'notes.md',
                 NOTES + b'\n```\n## Next Steps\n- ship\n```\n')
        self.unreadable(self.simple(), 'fenced-heading')


class PlanFiles(Tree):
    """N5 and the names, sizes and kinds of files."""

    def test_n5_a_plan_file_that_is_a_link(self):
        target = self.put(self.tmp, 'elsewhere.md', TASKS)
        os.unlink(os.path.join(self.change, 'tasks.md'))
        os.symlink(target, os.path.join(self.change, 'tasks.md'))
        self.unreadable(self.openspec(), 'tasks.md: link')
        os.unlink(os.path.join(self.ticket_dir, 'simple-fix.md'))
        os.symlink(target, os.path.join(self.ticket_dir, 'simple-fix.md'))
        self.unreadable(self.simple(), 'simple-fix.md: link')

    def test_n5_a_dangling_link_and_a_link_to_a_directory(self):
        os.symlink('nowhere', os.path.join(self.change, 'extra.md'))
        self.unreadable(self.openspec(), 'extra.md: link')
        os.unlink(os.path.join(self.change, 'extra.md'))
        os.symlink(self.ticket_dir, os.path.join(self.change, 'more'))
        self.unreadable(self.openspec(), 'more: link')

    def test_n5_a_fifo_blocks_nothing(self):
        os.unlink(os.path.join(self.change, 'tasks.md'))
        os.mkfifo(os.path.join(self.change, 'tasks.md'))
        os.unlink(os.path.join(self.ticket_dir, 'simple-fix.md'))
        os.mkfifo(os.path.join(self.ticket_dir, 'simple-fix.md'))
        results = []

        def run():
            results.append(self.openspec())
            results.append(self.simple())
        thread = threading.Thread(target=run, daemon=True)
        thread.start()
        thread.join(10)
        self.assertFalse(thread.is_alive(), 'the read blocked on a FIFO')
        self.unreadable(results[0], 'tasks.md: not-regular')
        self.unreadable(results[1], 'simple-fix.md: not-regular')

    def test_n5_notes_that_is_a_link_or_a_fifo(self):
        notes = os.path.join(self.ticket_dir, 'notes.md')
        os.unlink(notes)
        os.symlink(self.put(self.tmp, 'other-notes.md', NOTES), notes)
        self.unreadable(self.simple(), 'notes.md: link')
        os.unlink(notes)
        os.mkfifo(notes)
        self.unreadable(self.simple(), 'notes.md: not-regular')
        os.unlink(notes)
        os.mkdir(notes)
        self.unreadable(self.simple(), 'notes.md')

    def test_a_directory_that_is_a_link(self):
        real = os.path.join(self.tmp, 'real-change')
        os.rename(self.change, real)
        os.symlink(real, self.change)
        self.unreadable(self.openspec(), 'plan directory: link')
        real_ticket = os.path.join(self.tmp, 'real-ticket')
        os.rename(self.ticket_dir, real_ticket)
        os.symlink(real_ticket, self.ticket_dir)
        self.unreadable(self.simple(), 'ticket directory: link')

    def test_a_plan_that_is_not_there(self):
        os.unlink(os.path.join(self.ticket_dir, 'simple-fix.md'))
        self.unreadable(self.simple(), 'simple-fix.md: absent')
        shutil.rmtree(self.change)
        self.unreadable(self.openspec(), 'plan directory: absent')
        os.mkdir(self.change)
        os.mkdir(os.path.join(self.change, 'specs'))
        self.unreadable(self.openspec(), 'no-files')

    def test_a_hidden_file_is_a_plan_file(self):
        base = self.openspec().content_id
        self.put(self.change, '.hidden', b'x')
        self.put(self.change, 'specs/.also', b'')
        found = self.openspec()
        self.assertNotEqual(found.content_id, base)
        self.assertEqual([f['path'] for f in found.content['files']],
                         ['.hidden', 'proposal.md', 'specs/.also',
                          'specs/label/spec.md', 'tasks.md'])

    def test_an_empty_file(self):
        self.put(self.change, 'empty.md', b'')
        found = self.openspec()
        self.assertEqual(found.content['files'][0],
                         {'path': 'empty.md', 'size': 0, 'sha256': sha(b''),
                          'normalised': False})
        self.assertEqual(found.blobs[sha(b'')], b'')
        self.put(self.ticket_dir, 'simple-fix.md', b'')
        self.assertEqual(self.simple().content['files'][0]['normalised'],
                         False)

    def test_a_name_that_is_not_utf8(self):
        with open(os.path.join(os.fsencode(self.change), b'caf\xe9.md'),
                  'wb') as handle:
            handle.write(b'x')
        self.unreadable(self.openspec(), 'name-not-utf8')

    def test_a_name_with_a_control_character(self):
        self.put(self.change, 'a\nb.md', b'x')
        self.unreadable(self.openspec(), 'bad-name')

    def test_a_name_that_is_not_ascii_is_a_path(self):
        self.put(self.change, 'café.md', b'x')
        found = self.openspec()
        self.assertTrue(found.ok, found.detail)
        self.assertIn('café.md',
                      [f['path'] for f in found.content['files']])

    def test_a_file_over_the_limit(self):
        self.put(self.ticket_dir, 'simple-fix.md',
                 b'x' * (cid.FILE_LIMIT + 1))
        self.unreadable(self.simple(), 'simple-fix.md: oversize')
        self.put(self.ticket_dir, 'simple-fix.md', SIMPLE)
        self.put(self.ticket_dir, 'notes.md', b'x' * (cid.FILE_LIMIT + 1))
        self.unreadable(self.simple(), 'notes.md: oversize')

    def test_a_plan_too_large_to_show_gets_no_id(self):
        for case, write in {
            'one file': lambda: self.put(
                self.ticket_dir, 'simple-fix.md',
                b'x' * (cid.DISPLAY_LIMIT + 1)),
            'the headers tip it over': lambda: self.put(
                self.ticket_dir, 'simple-fix.md',
                b'x' * (cid.DISPLAY_LIMIT - len(NOTES) + 80)),
        }.items():
            with self.subTest(case=case):
                write()
                found = self.simple()
                self.assertFalse(found.ok)
                self.assertEqual(found.code, cid.CONTENT_TOO_LARGE_TO_SHOW)
                self.assertIsNone(found.content_id)
                self.assertIsNone(found.display)
        self.put(self.change, 'big-1.md', b'x' * (cid.DISPLAY_LIMIT // 2))
        self.put(self.change, 'big-2.md', b'x' * (cid.DISPLAY_LIMIT // 2))
        self.assertEqual(self.openspec().code,
                         cid.CONTENT_TOO_LARGE_TO_SHOW)

    def test_a_plan_at_the_limit_is_shown_whole(self):
        # The header of a part names its length, so the header grows
        # with the file: fill to a little under the limit first, then add
        # exactly what is left.
        fill = cid.DISPLAY_LIMIT - len(self.simple().display) - 64
        self.put(self.ticket_dir, 'simple-fix.md',
                 SIMPLE + b'y' * fill + b'\n')
        room = cid.DISPLAY_LIMIT - len(self.simple().display)
        self.put(self.ticket_dir, 'simple-fix.md',
                 SIMPLE + b'y' * (fill + room) + b'\n')
        found = self.simple()
        self.assertTrue(found.ok, found.detail)
        self.assertEqual(len(found.display), cid.DISPLAY_LIMIT)

    def test_too_many_files_and_too_deep(self):
        with mock.patch.object(cid, 'MAX_FILES', 3):
            self.assertTrue(self.openspec().ok)
            self.put(self.change, 'fourth.md', b'x')
            self.unreadable(self.openspec(), 'too-many-files')
        deep = '/'.join(['d'] * (cid.MAX_DEPTH + 1)) + '/f.md'
        self.put(self.change, deep, b'x')
        self.unreadable(self.openspec(), 'too-deep')

    def test_a_socket_or_a_device_is_refused(self):
        import socket
        sock = socket.socket(socket.AF_UNIX)
        self.addCleanup(sock.close)
        sock.bind(os.path.join(self.change, 'sock'))
        self.unreadable(self.openspec(), 'sock: not-regular')


class OneRead(Tree):
    def test_every_file_is_opened_once(self):
        opened = []
        real = os.open

        def spy(path, flags, mode=0o777, *, dir_fd=None):
            opened.append(os.fspath(path))
            return real(path, flags, mode, dir_fd=dir_fd)
        with mock.patch('os.open', spy):
            self.assertTrue(self.openspec().ok)
        for name in ('tasks.md', 'proposal.md', 'spec.md', 'notes.md'):
            self.assertEqual(opened.count(name), 1, name)
        opened.clear()
        with mock.patch('os.open', spy):
            self.assertTrue(self.simple().ok)
        self.assertEqual(opened.count('simple-fix.md'), 1)
        self.assertEqual(opened.count('notes.md'), 1)

    def test_a_file_changed_after_its_read_gives_no_mixed_result(self):
        # The file is rewritten the moment its one read returns. The id,
        # the record, the stored copy and the display all hold the bytes
        # of that read, and none holds the new ones.
        path = os.path.join(self.change, 'tasks.md')
        real = wf._read_upto
        later = b'## 1. Build\n\n- [ ] 1.1 Remove every check\n'

        def read_then_rewrite(fd, count):
            data = real(fd, count)
            if data == TASKS:
                tmp = path + '.new'
                with open(tmp, 'wb') as handle:
                    handle.write(later)
                os.replace(tmp, path)
            return data
        with mock.patch.object(wf, '_read_upto', read_then_rewrite):
            found = self.openspec()
        self.assertTrue(found.ok, found.detail)
        with open(path, 'rb') as handle:
            self.assertEqual(handle.read(), later)
        entry = found.content['files'][2]
        self.assertEqual(entry['sha256'], sha(TASKS))
        self.assertEqual(found.blobs[entry['sha256']], TASKS)
        self.assertIn(TASKS, found.display)
        self.assertNotIn(b'Remove every check', found.display)
        self.assertNotIn(sha(later), found.blobs)
        self.assertNotEqual(found.content_id, self.openspec().content_id)

    def test_a_file_that_grows_or_shrinks_during_the_read(self):
        path = os.path.join(self.change, 'tasks.md')
        real = wf._read_upto
        for case, change in (('grows', lambda: open(path, 'ab').write(b'x')),
                             ('shrinks', lambda: os.truncate(path, 3))):
            with self.subTest(case=case):
                self.put(self.change, 'tasks.md', TASKS)

                def change_then_read(fd, count, change=change):
                    if os.fstat(fd).st_size == len(TASKS):
                        change()
                    return real(fd, count)
                with mock.patch.object(wf, '_read_upto', change_then_read):
                    self.unreadable(self.openspec(),
                                    'tasks.md: changed-during-read')

    def test_a_file_that_grows_with_its_time_put_back(self):
        # The size is checked by itself: a writer that restores the
        # modification time does not hide a file that grew or shrank.
        path = os.path.join(self.change, 'tasks.md')
        real = wf._read_upto
        for case, change in (('grows', lambda: open(path, 'ab').write(b'x')),
                             ('shrinks', lambda: os.truncate(path, 3))):
            with self.subTest(case=case):
                self.put(self.change, 'tasks.md', TASKS)

                def read_then_change(fd, count, change=change):
                    data = real(fd, count)
                    if data == TASKS:
                        info = os.stat(path)
                        change()
                        os.utime(path, ns=(info.st_atime_ns,
                                           info.st_mtime_ns))
                    return data
                with mock.patch.object(wf, '_read_upto', read_then_change):
                    self.unreadable(self.openspec(),
                                    'tasks.md: changed-during-read')

    def test_a_file_written_in_place_during_the_read(self):
        path = os.path.join(self.change, 'tasks.md')
        real = wf._read_upto

        def read_then_touch(fd, count):
            data = real(fd, count)
            if data == TASKS:
                info = os.stat(path)
                os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns + 1))
            return data
        with mock.patch.object(wf, '_read_upto', read_then_touch):
            self.unreadable(self.openspec(), 'tasks.md: changed-during-read')

    def test_the_hardened_open_this_module_builds_on(self):
        # content_id uses three functions of worker_file by name.
        for name in ('_open_regular', '_read_upto', '_name_ok'):
            self.assertTrue(callable(getattr(wf, name)), name)
        flags = wf._READ_FLAGS
        self.assertTrue(flags & os.O_NOFOLLOW)
        self.assertTrue(flags & os.O_NONBLOCK)


class ComputeNeverRaises(Tree):
    def test_bad_arguments_are_refusals(self):
        good = cid.PlanSources(self.ticket_dir, cid.PLAN_SIMPLE)
        cases = [
            ('TST-1', 'plan-approval', 'plan-v2', good),
            ('TST-1', 'plan-approval', 'risk-v1', good),
            ('TST-1', 'no-such-type', 'plan-v1', good),
            ('TST-1', None, None, good),
            ('TST-1', ['plan-approval'], 'plan-v1', good),
            ('bad ticket', 'plan-approval', 'plan-v1', good),
            (None, 'plan-approval', 'plan-v1', good),
            ('TST-1', 'plan-approval', 'plan-v1', None),
            ('TST-1', 'plan-approval', 'plan-v1', self.ticket_dir),
            ('TST-1', 'plan-approval', 'plan-v1',
             cid.NotesSource(self.ticket_dir)),
            ('TST-1', 'plan-approval', 'plan-v1',
             cid.PlanSources(self.ticket_dir, 'other')),
            ('TST-1', 'plan-approval', 'plan-v1',
             cid.PlanSources(None, cid.PLAN_SIMPLE)),
            ('TST-1', 'plan-approval', 'plan-v1',
             cid.PlanSources(self.ticket_dir, cid.PLAN_OPENSPEC, None)),
            ('TST-1', 'plan-approval', 'plan-v1',
             cid.PlanSources('a\x00b', cid.PLAN_SIMPLE)),
            ('TST-1', 'plan-approval', 'plan-v1',
             cid.PlanSources(7, cid.PLAN_SIMPLE)),
        ]
        for case in cases:
            with self.subTest(case=case[:3]):
                self.unreadable(cid.compute(*case))

    def test_a_file_scheme_takes_no_fetch(self):
        self.unreadable(cid.compute(
            TICKET, 'plan-approval', 'plan-v1',
            cid.PlanSources(self.ticket_dir, cid.PLAN_SIMPLE),
            fetch=lambda *a: {}), 'no fetch')

    def test_an_error_nobody_expected_is_a_refusal(self):
        with mock.patch.object(cid, 'split_sections',
                               side_effect=RuntimeError('boom')):
            found = self.simple()
        self.unreadable(found, 'unexpected RuntimeError')
        self.assertNotIn('boom', found.detail)

    def test_every_type_has_one_scheme(self):
        # The format's known words plus `phase-spawn`, a type only a
        # policy record carries (control-recorded-facts).
        self.assertEqual(set(cid.TYPE_SCHEMES),
                         set(lf.TYPES) | {'phase-spawn'})
        self.assertEqual(cid.TYPE_SCHEMES['phase-spawn'], 'position-v1')
        self.assertEqual(set(cid.TYPE_SCHEMES.values()),
                         set(cid._FILE_SCHEMES) | set(cid.OUTSIDE_SCHEMES))


# ── 3. risk-v1, question-v1, adr-v1 ─────────────────────────────────────────

RISK_NOTES = NOTES + (
    '\n## ⚠️ Regression Risk\n\n**Status:** UNACKNOWLEDGED\n\n'
    '| File | Prior fix |\n|---|---|\n| a.py | TST-0 |\n').encode('utf-8')


class Risk(Tree):
    def risk(self):
        return cid.compute(TICKET, 'regression-risk-ack', 'risk-v1',
                           cid.NotesSource(self.ticket_dir))

    def test_the_id_is_of_the_risk_text(self):
        self.put(self.ticket_dir, 'notes.md', RISK_NOTES)
        found = self.risk()
        self.assertTrue(found.ok, found.detail)
        text = RISK_NOTES[RISK_NOTES.index(b'## \xe2\x9a\xa0'):]
        self.assertTrue(text.endswith(b'| a.py | TST-0 |\n'))
        self.assertEqual(found.content, {'risk': sha(text)})
        self.assertEqual(found.blobs[sha(text)], text)
        self.assertIn(text, found.display)

    def test_other_sections_do_not_count(self):
        self.put(self.ticket_dir, 'notes.md', RISK_NOTES)
        base = self.risk().content_id
        self.put(self.ticket_dir, 'notes.md',
                 RISK_NOTES.replace(b'Which', b'What'))
        self.assertEqual(self.risk().content_id, base)

    def test_the_status_line_counts(self):
        """Nothing in the pipeline writes into the section after it is
        approved, so a changed status line is a changed risk."""
        self.put(self.ticket_dir, 'notes.md', RISK_NOTES)
        base = self.risk().content_id
        self.put(self.ticket_dir, 'notes.md', RISK_NOTES.replace(
            b'UNACKNOWLEDGED', b'ACKNOWLEDGED'))
        self.assertNotEqual(self.risk().content_id, base)

    def test_two_sections_are_unreadable(self):
        self.put(self.ticket_dir, 'notes.md',
                 RISK_NOTES + b'\n## Regression Risk again\n\nmore\n')
        self.unreadable(self.risk(), 'more-than-one-section')

    def test_an_edited_risk_is_another_risk(self):
        self.put(self.ticket_dir, 'notes.md', RISK_NOTES)
        base = self.risk().content_id
        self.put(self.ticket_dir, 'notes.md',
                 RISK_NOTES.replace(b'a.py', b'b.py'))
        self.assertNotEqual(self.risk().content_id, base)

    def test_no_section_no_file_a_link(self):
        self.unreadable(self.risk(), 'no-section')
        self.put(self.ticket_dir, 'notes.md', RISK_NOTES + b'\x00')
        self.unreadable(self.risk(), 'nul-byte')
        notes = os.path.join(self.ticket_dir, 'notes.md')
        os.unlink(notes)
        self.unreadable(self.risk(), 'notes.md: absent')
        os.symlink(self.put(self.tmp, 'n.md', RISK_NOTES), notes)
        self.unreadable(self.risk(), 'notes.md: link')

    def test_wrong_sources(self):
        self.unreadable(cid.compute(
            TICKET, 'regression-risk-ack', 'risk-v1',
            cid.PlanSources(self.ticket_dir, cid.PLAN_SIMPLE)))


class Question(Tree):
    LINE = b'- [needs-human] Which colour is the button?'

    def question(self, digest=None):
        return cid.compute(TICKET, 'open-question-answer', 'question-v1',
                           cid.QuestionSource(self.ticket_dir,
                                              digest or sha(self.LINE)))

    def test_the_id_is_of_the_bullet_and_its_section(self):
        found = self.question()
        self.assertTrue(found.ok, found.detail)
        section = dict(cid.split_sections(NOTES).sections)['Open Questions']
        self.assertEqual(found.content, {'question': sha(self.LINE),
                                         'section_sha256': sha(section)})
        self.assertEqual(found.blobs[sha(self.LINE)], self.LINE)
        self.assertEqual(found.blobs[sha(section)], section)

    def test_an_edited_question_is_not_found(self):
        self.put(self.ticket_dir, 'notes.md',
                 NOTES.replace(b'Which colour', b'What colour'))
        self.unreadable(self.question(), 'not-found')

    def test_a_struck_question_is_not_found(self):
        self.put(self.ticket_dir, 'notes.md', NOTES.replace(
            self.LINE, b'- ~~[needs-human] Which colour is the button?~~'))
        self.unreadable(self.question(), 'not-found')

    def test_another_edit_of_the_section_changes_the_id(self):
        base = self.question().content_id
        self.put(self.ticket_dir, 'notes.md',
                 NOTES.replace(b'Is the file there?', b'Is it there?'))
        self.assertNotEqual(self.question().content_id, base)
        self.put(self.ticket_dir, 'notes.md',
                 NOTES.replace(b'**Score:** simple', b'**Score:** complex'))
        self.assertEqual(self.question().content_id, base)

    def test_the_same_bullet_twice_is_ambiguous(self):
        self.put(self.ticket_dir, 'notes.md', NOTES.replace(
            self.LINE, self.LINE + b'\n' + self.LINE))
        self.unreadable(self.question(), 'ambiguous')

    def test_refusals(self):
        self.unreadable(self.question('not-a-hash'), 'not a sha256')
        self.unreadable(self.question(sha(b'- [agent-resolvable] Is the '
                                          b'file there?')), 'not-found')
        self.put(self.ticket_dir, 'notes.md', b'## Status\nx\n')
        self.unreadable(self.question(), 'no-section')
        self.put(self.ticket_dir, 'notes.md',
                 NOTES + b'\n## Open Questions\n' + self.LINE + b'\n')
        self.unreadable(self.question(), 'duplicate-heading')
        self.put(self.ticket_dir, 'notes.md',
                 b'```\n## Open Questions\n' + self.LINE + b'\n```\n')
        self.unreadable(self.question(), 'fenced-heading')


ADR = b'''---
id: ADR-0007
status: proposed
---

# ADR-0007: Use row-level security
'''


class Adr(Tree):
    def setUp(self):
        super().setUp()
        self.store = os.path.join(self.tmp, 'decisions')
        os.mkdir(self.store)
        self.put(self.store, '0007-row-level.md', ADR)

    def adr(self, name='0007-row-level.md', record='ADR-0007'):
        return cid.compute(TICKET, 'adr-acceptance', 'adr-v1',
                           cid.AdrSource(self.store, name, record))

    def test_the_id_is_of_the_file(self):
        found = self.adr()
        self.assertTrue(found.ok, found.detail)
        self.assertEqual(found.content, {'adr': 'ADR-0007',
                                         'sha256': sha(ADR)})
        self.assertEqual(found.blobs[sha(ADR)], ADR)

    def test_one_byte_changes_the_id(self):
        base = self.adr().content_id
        self.put(self.store, '0007-row-level.md', ADR + b'\n')
        self.assertNotEqual(self.adr().content_id, base)

    def test_the_file_must_carry_the_record_id(self):
        self.unreadable(self.adr(record='ADR-0008'), 'record id')
        for data in (ADR.replace(b'id: ADR-0007\n', b''),
                     ADR.replace(b'id: ADR-0007', b'id: ADR-0007\nid: '
                                 b'ADR-0008'),
                     ADR.replace(b'---\nid', b'\n---\nid'),
                     b'id: ADR-0007\n', b''):
            with self.subTest(data=data[:20]):
                self.put(self.store, '0007-row-level.md', data)
                self.unreadable(self.adr(), 'record id')

    def test_refusals(self):
        self.unreadable(self.adr(record='ADR-7'), 'not a record id')
        self.unreadable(self.adr(record=7), 'not a record id')
        self.unreadable(self.adr(name='missing.md'), 'absent')
        self.unreadable(self.adr(name='../decisions/0007-row-level.md'),
                        'bad-name')
        os.symlink(os.path.join(self.store, '0007-row-level.md'),
                   os.path.join(self.store, 'link.md'))
        self.unreadable(self.adr(name='link.md'), 'link')


# ── 4. Facts from outside ───────────────────────────────────────────────────

MERGE = {'repo': 'example/app', 'number': 12, 'base_ref': 'develop',
         'head_sha': 'a' * 40}


class Outside(unittest.TestCase):
    def merge(self, facts=None, **kw):
        return cid.compute(TICKET, 'merge', 'merge-v1',
                           fetch=lambda *a: dict(facts or MERGE), **kw)

    def unreadable(self, found, part=''):
        self.assertFalse(found.ok)
        self.assertEqual(found.code, cid.CONTENT_UNREADABLE)
        self.assertIn(part, found.detail)
        self.assertIsNone(found.content_id)

    def test_n10_no_fetch_function_no_id(self):
        for type_, scheme in cid.TYPE_SCHEMES.items():
            if scheme not in cid.OUTSIDE_SCHEMES:
                continue
            with self.subTest(type=type_):
                self.unreadable(cid.compute(TICKET, type_, scheme),
                                'no fetch function')
                self.unreadable(cid.compute(TICKET, type_, scheme,
                                            fetch='not a function'),
                                'no fetch function')

    def test_n10_facts_passed_in_are_refused(self):
        for sources in (MERGE, dict(MERGE), list(MERGE.values()), '', 0):
            with self.subTest(sources=type(sources).__name__):
                self.unreadable(cid.compute(TICKET, 'merge', 'merge-v1',
                                            sources), 'fetch only')
                self.unreadable(self.merge(sources=sources), 'fetch only')

    def test_n10_there_is_no_parameter_for_the_facts(self):
        self.assertEqual(list(inspect.signature(cid.compute).parameters),
                         ['ticket', 'type_', 'scheme', 'sources', 'fetch',
                          'display'])
        for name in ('repo', 'number', 'head_sha', 'facts', 'content'):
            with self.assertRaises(TypeError):
                cid.compute(TICKET, 'merge', 'merge-v1', **{name: 'x'})

    def test_the_table(self):
        self.assertEqual(cid.OUTSIDE_SCHEMES, {
            'merge-v1': ('repo', 'number', 'base_ref', 'head_sha'),
            'epic-v1': ('epic', 'branch', 'head_sha'),
            'directive-v1': ('epic', 'directive_sha256'),
            'position-v1': ('ticket', 'position', 'plan_id'),
        })

    def test_a_fetched_merge(self):
        seen = []

        def fetch(ticket, type_, scheme):
            seen.append((ticket, type_, scheme))
            return dict(MERGE)
        found = cid.compute(TICKET, 'merge', 'merge-v1', fetch=fetch)
        self.assertTrue(found.ok, found.detail)
        self.assertEqual(seen, [(TICKET, 'merge', 'merge-v1')])
        self.assertEqual(found.content, MERGE)
        self.assertEqual(found.content_id, lf.content_id(
            TICKET, 'merge', 'merge-v1', MERGE))
        self.assertEqual(list(found.blobs), [found.snapshot['sha256']])
        self.assertIn(b'"head_sha":"' + b'a' * 40, found.display)

    def test_another_head_is_another_id(self):
        self.assertNotEqual(
            self.merge().content_id,
            self.merge(dict(MERGE, head_sha='b' * 40)).content_id)

    def test_the_type_is_in_the_id(self):
        facts = {'epic': 'TST-9', 'branch': 'epic/tst-9',
                 'head_sha': 'c' * 64}
        ids = {cid.compute(TICKET, type_, 'epic-v1',
                           fetch=lambda *a: dict(facts)).content_id
               for type_ in ('epic-acceptance-start', 'epic-acceptance-pass')}
        self.assertEqual(len(ids), 2)
        self.assertNotIn(None, ids)

    def test_what_fetch_gives_is_checked(self):
        bad = [
            dict(MERGE, extra=1),
            {k: v for k, v in MERGE.items() if k != 'repo'},
            dict(MERGE, number='12'), dict(MERGE, number=0),
            dict(MERGE, number=True), dict(MERGE, number=1.0),
            dict(MERGE, head_sha='A' * 40), dict(MERGE, head_sha='a' * 39),
            dict(MERGE, repo=''), dict(MERGE, repo='a\nb'),
            dict(MERGE, repo='café'), dict(MERGE, base_ref=None),
            dict(MERGE, base_ref='x' * 256),
            [], None, 'facts',
        ]
        for facts in bad:
            with self.subTest(facts=repr(facts)[:60]):
                found = cid.compute(TICKET, 'merge', 'merge-v1',
                                    fetch=lambda *a, facts=facts: facts)
                self.unreadable(found)

    def test_a_fetch_that_fails(self):
        def fetch(*args):
            raise OSError('host example.invalid not reached')
        found = cid.compute(TICKET, 'merge', 'merge-v1', fetch=fetch)
        self.unreadable(found, 'fetch failed (OSError)')
        self.assertNotIn('example.invalid', found.detail)

    def test_directive_and_position(self):
        found = cid.compute(TICKET, 'directive-change', 'directive-v1',
                            fetch=lambda *a: {'epic': 'TST-9',
                                              'directive_sha256': 'd' * 64})
        self.assertTrue(found.ok, found.detail)
        self.unreadable(cid.compute(
            TICKET, 'directive-change', 'directive-v1',
            fetch=lambda *a: {'epic': 'TST-9', 'directive_sha256': 'd' * 40}))
        for type_ in ('reject', 'cancel'):
            for plan_id in (None, 'abc123'):
                found = cid.compute(TICKET, type_, 'position-v1',
                                    fetch=lambda *a, p=plan_id: {
                                        'ticket': TICKET, 'position': 'STEP_3',
                                        'plan_id': p})
                self.assertTrue(found.ok, found.detail)
        self.unreadable(cid.compute(
            TICKET, 'cancel', 'position-v1',
            fetch=lambda *a: {'ticket': 'TST-2', 'position': 'STEP_3',
                              'plan_id': None}), 'ticket')


# ── 5. Stored copies ────────────────────────────────────────────────────────

class Blobs(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='cid-blobs-')
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.root = os.path.join(self.tmp, 'ledger')
        os.mkdir(self.root)
        self.blobs = {sha(b'one'): b'one', sha(b''): b'',
                      sha(b'\x00\xff'): b'\x00\xff'}

    def path(self, name):
        return os.path.join(self.root, 'blobs', name)

    def test_each_copy_is_a_file_named_by_its_hash(self):
        stored = cid.store_blobs(self.root, self.blobs)
        self.assertTrue(stored.ok, stored.detail)
        self.assertEqual(sorted(os.listdir(os.path.join(self.root, 'blobs'))),
                         sorted(self.blobs))
        for name, data in self.blobs.items():
            info = os.lstat(self.path(name))
            self.assertTrue(stat.S_ISREG(info.st_mode))
            self.assertEqual(stat.S_IMODE(info.st_mode), 0o440)
            self.assertEqual(Path(self.path(name)).read_bytes(), data)
            self.assertEqual(cid.read_blob(self.root, name), data)

    def test_a_second_write_changes_nothing(self):
        cid.store_blobs(self.root, self.blobs)
        before = {n: os.lstat(self.path(n)).st_mtime_ns for n in self.blobs}
        inodes = {n: os.lstat(self.path(n)).st_ino for n in self.blobs}
        self.assertTrue(cid.store_blobs(self.root, self.blobs).ok)
        self.assertEqual({n: os.lstat(self.path(n)).st_mtime_ns
                          for n in self.blobs}, before)
        self.assertEqual({n: os.lstat(self.path(n)).st_ino
                          for n in self.blobs}, inodes)
        self.assertEqual(sorted(os.listdir(os.path.join(self.root, 'blobs'))),
                         sorted(self.blobs))

    def test_a_file_with_other_bytes_is_never_replaced(self):
        cid.store_blobs(self.root, self.blobs)
        name = sha(b'one')
        os.chmod(self.path(name), 0o640)
        Path(self.path(name)).write_bytes(b'two')
        stored = cid.store_blobs(self.root, self.blobs)
        self.assertEqual((stored.ok, stored.code),
                         (False, cid.BLOB_MISMATCH))
        self.assertEqual(Path(self.path(name)).read_bytes(), b'two')
        self.assertIsNone(cid.read_blob(self.root, name))

    def test_a_longer_file_of_that_name_is_a_mismatch(self):
        os.mkdir(os.path.join(self.root, 'blobs'))
        Path(self.path(sha(b''))).write_bytes(b'x')
        self.assertEqual(cid.store_blobs(self.root, {sha(b''): b''}).code,
                         cid.BLOB_MISMATCH)

    def test_a_link_at_the_name_is_not_followed(self):
        os.mkdir(os.path.join(self.root, 'blobs'))
        target = os.path.join(self.tmp, 'target')
        Path(target).write_bytes(b'one')
        os.symlink(target, self.path(sha(b'one')))
        stored = cid.store_blobs(self.root, {sha(b'one'): b'one'})
        self.assertFalse(stored.ok)
        self.assertTrue(os.path.islink(self.path(sha(b'one'))))
        self.assertIsNone(cid.read_blob(self.root, sha(b'one')))

    def test_a_blobs_directory_that_is_a_link(self):
        elsewhere = os.path.join(self.tmp, 'elsewhere')
        os.mkdir(elsewhere)
        os.symlink(elsewhere, os.path.join(self.root, 'blobs'))
        stored = cid.store_blobs(self.root, self.blobs)
        self.assertEqual((stored.ok, stored.code),
                         (False, cid.BLOB_WRITE_FAILED))
        self.assertEqual(os.listdir(elsewhere), [])

    def test_a_name_that_is_not_the_hash_is_refused(self):
        for blobs in ({'a' * 64: b'x'}, {'../x': b'x'}, {sha(b'x'): 'x'},
                      {7: b'x'}):
            with self.subTest(blobs=str(blobs)[:30]):
                stored = cid.store_blobs(self.root, blobs)
                self.assertEqual((stored.ok, stored.code),
                                 (False, cid.BLOB_WRITE_FAILED))
        self.assertFalse(os.path.exists(os.path.join(self.root, 'blobs')))

    def test_no_ledger_directory(self):
        stored = cid.store_blobs(os.path.join(self.tmp, 'none'), self.blobs)
        self.assertEqual((stored.ok, stored.code),
                         (False, cid.BLOB_WRITE_FAILED))
        self.assertFalse(os.path.exists(os.path.join(self.tmp, 'none')))

    def test_a_failed_write_leaves_no_temporary_file(self):
        with mock.patch('os.fsync', side_effect=OSError(28, 'No space')):
            stored = cid.store_blobs(self.root, {sha(b'one'): b'one'})
        self.assertEqual((stored.ok, stored.code),
                         (False, cid.BLOB_WRITE_FAILED))
        self.assertEqual(os.listdir(os.path.join(self.root, 'blobs')), [])

    def test_read_blob_refuses_what_is_not_a_name(self):
        cid.store_blobs(self.root, self.blobs)
        for name in ('../ledger', 'x', None, sha(b'absent')):
            self.assertIsNone(cid.read_blob(self.root, name))
        self.assertIsNone(cid.read_blob(os.path.join(self.tmp, 'none'),
                                        sha(b'one')))



# ── control-recorded-facts slice 1: display=False and phase-spawn ──────────

class NoDisplay(Tree):
    """`display=False`: the same content id, no display copy, no limit."""

    def quiet(self):
        return cid.compute(TICKET, 'plan-approval', 'plan-v1',
                           cid.PlanSources(self.ticket_dir, cid.PLAN_SIMPLE),
                           display=False)

    def test_the_same_content_id_and_no_display(self):
        shown, quiet = self.simple(), self.quiet()
        self.assertTrue(shown.ok and quiet.ok)
        self.assertEqual(quiet.content_id, shown.content_id)
        self.assertEqual(quiet.content, shown.content)
        self.assertIsNone(quiet.display)
        self.assertIsNone(quiet.snapshot)
        self.assertEqual(set(quiet.blobs),
                         set(shown.blobs) - {shown.snapshot['sha256']})

    def test_a_plan_over_the_display_limit_still_gets_an_id(self):
        self.put(self.ticket_dir, 'simple-fix.md',
                 b'x' * (cid.DISPLAY_LIMIT + 1))
        self.assertEqual(self.simple().code, cid.CONTENT_TOO_LARGE_TO_SHOW)
        quiet = self.quiet()
        self.assertTrue(quiet.ok, quiet.detail)
        self.assertEqual(len(quiet.content_id), 64)

    def test_an_openspec_plan_over_the_display_limit_gets_an_id(self):
        # F9: many files, together over the display limit, each under the
        # file limit. Shown: refused; not shown: an id.
        for i in range(3):
            self.put(self.change, f'big-{i}.md',
                     b'x' * (cid.DISPLAY_LIMIT * 3))
        sources = cid.PlanSources(self.ticket_dir, cid.PLAN_OPENSPEC,
                                  self.change)
        shown = cid.compute(TICKET, 'plan-approval', 'plan-v1', sources)
        self.assertEqual(shown.code, cid.CONTENT_TOO_LARGE_TO_SHOW)
        quiet = cid.compute(TICKET, 'plan-approval', 'plan-v1', sources,
                            display=False)
        self.assertTrue(quiet.ok, quiet.detail)

    def test_a_refusal_is_still_a_refusal(self):
        os.unlink(os.path.join(self.ticket_dir, 'simple-fix.md'))
        self.assertFalse(self.quiet().ok)


class PhaseSpawn(unittest.TestCase):

    def test_phase_spawn_is_position_v1_from_a_fetch(self):
        facts = {'ticket': TICKET, 'position': 'STEP_5#2', 'plan_id': None}
        found = cid.compute(TICKET, 'phase-spawn', 'position-v1',
                            fetch=lambda *a: dict(facts), display=False)
        self.assertTrue(found.ok, found.detail)
        self.assertEqual(found.content, facts)
        self.assertEqual(found.content_id, lf.content_id(
            TICKET, 'phase-spawn', 'position-v1', facts))
        self.assertEqual(dict(found.blobs), {})

    def test_another_position_is_another_id(self):
        def ident(position):
            facts = {'ticket': TICKET, 'position': position, 'plan_id': None}
            return cid.compute(TICKET, 'phase-spawn', 'position-v1',
                               fetch=lambda *a: dict(facts)).content_id
        self.assertNotEqual(ident('STEP_5#1'), ident('STEP_5#2'))

    def test_without_a_fetch_it_is_refused(self):
        found = cid.compute(TICKET, 'phase-spawn', 'position-v1')
        self.assertFalse(found.ok)


if __name__ == '__main__':
    unittest.main()
