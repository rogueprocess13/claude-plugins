"""`content_id.py` against the bash binding, on one set of files.

`plan-v1` and `risk-v1` are their own rules on bytes. They do not claim
to equal `ticket-auto-pipeline/lib/plan-binding.sh` and
`regression_risk_fingerprint`. This test runs the real bash functions
on a corpus, **prints every difference**, and fails only on a difference
whose cause `fleet-controller/docs/decision-ledger.md` does not name
(the table under "Known differences from the bash binding", first
column).

1. The tick rule. `plan_binding_normalize` (sed) against
   `normalise_ticks`: causes `fence` and `whitespace`.
2. Which bytes the rule touches. The bash rule runs on every plan file;
   `plan-v1` on an openspec `tasks.md` and on one section of
   `simple-fix.md`: causes `file-scope` and `section`.
3. The Regression Risk text. `regression_risk_fingerprint` (awk) hashes
   a cleaned text; `risk_text` is the exact bytes of one section. The
   two are never the same hash. This part only **reports**: per case
   whether each side found a section, and for a set of edits whether
   each side saw the edit. Cause `risk-raw`.

A Python model of the sed rule is held to the real sed first, so a
difference is explained from the model and not guessed.
"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

FLEET = Path(__file__).resolve().parent.parent.parent
REPO = FLEET.parent
sys.path.insert(0, str(FLEET))

from fleetd import content_id as cid  # noqa: E402

PIPELINE_LIB = REPO / 'ticket-auto-pipeline' / 'lib'
DOC = FLEET / 'docs' / 'decision-ledger.md'
DOC_HEADING = '### Known differences from the bash binding'
NBSP = b'\xc2\xa0'

# The sed rule of plan_binding_normalize, as a model: every line, no
# fences, and the white space of the C locale's [[:space:]].
_SED = re.compile(rb'\A([ \t\n\v\f\r]*(?:[-*+]|[0-9]+[.)])[ \t\n\v\f\r]+)'
                  rb'\[[xX]\]')

TICK_CORPUS = {
    'plain': b'- [x] a\n- [ ] b\n* [X] c\n+ [x] d\n',
    'numbered': b'1. [x] a\n2) [X] b\n10) [x] c\n',
    'nested': b'- a\n  - [x] b\n    - [X] c\n\t- [x] d\n',
    'tab after the bullet': b'-\t[x] a\n',
    'CRLF': b'- [x] a\r\n- [X] b\r\n',
    'no final newline': b'- [x] a',
    'empty': b'',
    'non-breaking space': b'-' + NBSP + b'[x] a\n',
    'not a list': b'a - [x] b\n-[x] c\n> - [x] d\n',
    'two boxes': b'- [x] [x]\n',
    'not UTF-8': b'- [x] \xff\xfe\n',
    'fence': b'```\n- [x] a\n```\n- [x] b\n',
    'tilde fence with a language': b'~~~md\n- [x] a\n~~~\n- [x] b\n',
    'fence never closed': b'- [x] a\n```\n- [x] b\n',
    'vertical tab': b'-\x0b[x] a\n',
    'form feed': b'-\x0c[x] a\n- [x] b\n',
    'carriage return in the indent': b'\r- [x] a\n',
    'fence and form feed': b'```\n- [x] a\n```\n-\x0c[x] b\n',
}
# The cases that must differ, so the report is not empty by accident.
TICK_EXPECTED = {
    'fence': {'fence'},
    'tilde fence with a language': {'fence'},
    'fence never closed': {'fence'},
    'vertical tab': {'whitespace'},
    'form feed': {'whitespace'},
    'carriage return in the indent': {'whitespace'},
    'fence and form feed': {'fence', 'whitespace'},
}

SIMPLE_FIX = (b'# Simple fix\n\n## Changes\n\n- [x] outside the checklist\n\n'
              b'## Completion Checklist\n\n- [x] inside\n- [ ] open\n\n'
              b'## PR Review #1\n\n- [x] 1.1 a review item\n')

ARROW = '→'
RISK_CORPUS = {
    'plain': '## Regression Risk\n\n| a.py | TST-0 |\n',
    'status and instructions': (
        '## ⚠️ Regression Risk\n**Status:** UNACKNOWLEDGED\n'
        f'{ARROW} Edit this file and change Status to `ACKNOWLEDGED` before '
        'running `/ticket-implement TST-1`.\n'
        f'{ARROW} A person acknowledges this from a terminal: `bash '
        '~/.claude/skills/lib/regression-ack.sh TST-1`. An edit here does '
        'not.\nreal   risk\t text \n'),
    'almost boilerplate': (
        '## Regression Risk\n**Status:** ACKNOWLEDGED by me\n'
        f'{ARROW} Edit this file\n**Status:**  ACKNOWLEDGED\n'),
    'levels': ('### Regression risk\na\n#### deeper\nb\n### next\nno\n'
               '## REGRESSION RISK again\nc\n# top\nd\n'),
    'CRLF and no final newline': '## Regression Risk\r\na\r\n\r\nb',
    'indent': '   ## Regression Risk\na\n    ## Regression Risk\nb\n',
    'empty section': '## Regression Risk\n\n## Next\na\n',
    'blank end': '## Regression Risk\na\n\n\n',
    'no section': '## Other\na\n',
    'not a heading': '##Regression Risk\na\n# Regression Risk\nb\n',
    'empty file': '',
    'a NUL byte': '## Regression Risk\na\x00b\n',
    'not ASCII': '## Regression Risk\nnaïve → café\n',
    # U+212A KELVIN SIGN: an awk that folds case by the locale may read
    # it as `k`. On bytes it is three bytes that are not `k`.
    'kelvin sign': '## Regression RisK\na\n',
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def documented_causes():
    """The cause names of the docs' table: the first cell of each row,
    in backticks."""
    text = DOC.read_text(encoding='utf-8')
    if DOC_HEADING not in text:
        return set()
    section = text.split(DOC_HEADING, 1)[1].split('\n#', 1)[0]
    return set(re.findall(r'^\| `([a-z-]+)` \|', section, re.MULTILINE))


def sed_model(data):
    if not data:
        return data
    tail = b'' if data.endswith(b'\n') else None
    lines = data.split(b'\n')
    if tail is not None:
        lines.pop()
    out = b'\n'.join(_SED.sub(rb'\1[ ]', line) for line in lines)
    return out + (b'\n' if tail is not None else b'')


@unittest.skipUnless(shutil.which('bash') and shutil.which('sed')
                     and shutil.which('awk'), 'needs bash, sed and awk')
class Compare(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix='cid-compare-')
        cls.documented = documented_causes()

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def bash(self, script, data, locale='C'):
        path = os.path.join(self.tmp, 'input')
        Path(path).write_bytes(data)
        env = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
               'HOME': self.tmp}
        if locale:
            env['LC_ALL'] = locale
        else:
            for name in ('LC_ALL', 'LC_CTYPE', 'LANG'):
                if name in os.environ:
                    env[name] = os.environ[name]
        return subprocess.run(['bash', '-c', script, 'bash', path], env=env,
                              capture_output=True, timeout=60)

    def bash_normalise(self, data):
        done = self.bash(f'source {PIPELINE_LIB}/plan-binding.sh; '
                         'plan_binding_normalize "$1"', data)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def report(self, what, name, causes):
        print(f'\ndifference ({what}) {name!r}: {", ".join(sorted(causes))}',
              file=sys.stderr)

    def named(self, what, name, causes):
        self.report(what, name, causes)
        self.assertLessEqual(
            set(causes), self.documented,
            f'{what} {name!r}: a difference from the bash binding that '
            f'{DOC.name} does not name under "{DOC_HEADING[4:]}"')

    def tick_causes(self, ours, theirs, original):
        """Why each differing line differs. `unexplained` for a line
        that neither a fence nor the wider white space accounts for."""
        self.assertEqual(len(ours), len(theirs))
        lines = original.split(b'\n')
        fenced = cid.fence_flags(lines)
        ours, theirs = ours.split(b'\n'), theirs.split(b'\n')
        causes = set()
        for index, line in enumerate(lines):
            if ours[index] == theirs[index]:
                continue
            if fenced[index]:
                causes.add('fence')
            elif _SED.match(line) and cid._untick(line) == line:
                causes.add('whitespace')
            else:
                causes.add('unexplained')
        return causes

    # ── 1. The tick rule ──

    def test_the_model_is_the_real_sed(self):
        for name, data in TICK_CORPUS.items():
            with self.subTest(name=name):
                self.assertEqual(sed_model(data), self.bash_normalise(data))
        self.assertEqual(sed_model(SIMPLE_FIX),
                         self.bash_normalise(SIMPLE_FIX))

    def test_the_tick_rule_differs_only_where_the_docs_say(self):
        seen = {}
        for name, data in TICK_CORPUS.items():
            with self.subTest(name=name):
                causes = self.tick_causes(cid.normalise_ticks(data),
                                          self.bash_normalise(data), data)
                if causes:
                    self.named('tick rule', name, causes)
                    seen[name] = causes
        self.assertEqual(seen, TICK_EXPECTED)

    # ── 2. Which bytes the rule touches ──

    def test_simple_fix_only_the_checklist_section(self):
        ours, applied = cid.simple_fix_checklist_exception(SIMPLE_FIX)
        self.assertTrue(applied)
        theirs = self.bash_normalise(SIMPLE_FIX)
        found = cid.split_sections(SIMPLE_FIX)
        inside = b''
        differing = set()
        offset = len(found.preamble)
        for name, body in found.sections:
            if ours[offset:offset + len(body)] != theirs[
                    offset:offset + len(body)]:
                differing.add(name)
            if name == cid.CHECKLIST_HEADING:
                inside = body
            offset += len(body)
        self.assertEqual(differing, {'Changes', 'PR Review #1'})
        self.assertNotIn(cid.CHECKLIST_HEADING, differing)
        self.assertIn(b'- [x] inside', inside)
        self.named('simple-fix.md', 'boxes outside the checklist',
                   {'section'})

    def test_other_plan_files_are_hashed_raw(self):
        data = b'# Why\n\n- [x] a box in a proposal\n'
        self.assertNotEqual(self.bash_normalise(data), data)
        root = os.path.join(self.tmp, 'change')
        ticket = os.path.join(self.tmp, 'ticket')
        os.makedirs(root, exist_ok=True)
        os.makedirs(ticket, exist_ok=True)
        Path(root, 'proposal.md').write_bytes(data)
        Path(root, 'tasks.md').write_bytes(b'- [x] 1.1\n')
        found = cid.compute('TST-1', 'plan-approval', 'plan-v1',
                            cid.PlanSources(ticket, cid.PLAN_OPENSPEC, root))
        self.assertTrue(found.ok, found.detail)
        by_path = {f['path']: f for f in found.content['files']}
        self.assertEqual(by_path['proposal.md']['sha256'], sha(data))
        self.assertEqual(by_path['tasks.md']['sha256'],
                         sha(self.bash_normalise(b'- [x] 1.1\n')))
        self.named('openspec plan', 'a box in proposal.md', {'file-scope'})

    # ── 3. The Regression Risk text ──

    def bash_risk(self, data, locale):
        done = self.bash(f'source {PIPELINE_LIB}/regression-risk.sh; '
                         'regression_risk_fingerprint "$1"', data, locale)
        return done.returncode, done.stdout.decode('ascii', 'replace').strip()

    def our_risk(self, data):
        text, error = cid.risk_text(data)
        return (error, '') if text is None else ('found', sha(text))

    def test_the_risk_text_is_reported_against_the_bash_fingerprint(self):
        """A report, not a gate: no difference between the two rules
        fails this test. It fails only when the bash function cannot be
        run at all."""
        for name, notes in RISK_CORPUS.items():
            data = notes.encode('utf-8')
            code, _ = self.bash_risk(data, 'C')
            self.assertIn(code, (0, 1, 2), name)
            ours, _ = self.our_risk(data)
            print(f'content-id compare: risk text: {name}: bash rc={code}, '
                  f'risk-v1 {ours} (documented: risk-raw)')
        self.assertIn('risk-raw', self.documented)

    def test_edits_one_rule_sees_and_the_other_does_not(self):
        """Also a report. Each edit is one the bash fingerprint was
        written to pass over; `risk-v1` is expected to see every one,
        and that half is asserted."""
        base = ('## Regression Risk\n\n**Status:** UNACKNOWLEDGED\n\n'
                '| a.py | TST-0 |\n')
        edits = {
            'status line': base.replace('UNACKNOWLEDGED', 'ACKNOWLEDGED'),
            'two spaces': base.replace('| a.py', '|  a.py'),
            'a blank line more': base + '\n',
            'CRLF': base.replace('\n', '\r\n'),
            'heading case': base.replace('Risk', 'RISK'),
        }
        _, bash_base = self.bash_risk(base.encode('utf-8'), 'C')
        _, our_base = self.our_risk(base.encode('utf-8'))
        for name, notes in edits.items():
            with self.subTest(name=name):
                data = notes.encode('utf-8')
                _, bash_now = self.bash_risk(data, 'C')
                _, our_now = self.our_risk(data)
                print(f'content-id compare: risk edit: {name}: bash '
                      f'{"sees" if bash_now != bash_base else "passes over"}'
                      f' it, risk-v1 '
                      f'{"sees" if our_now != our_base else "passes over"}'
                      f' it (documented: risk-raw)')
                self.assertNotEqual(our_now, our_base)

    # ── The docs ──

    def test_the_docs_name_every_cause_this_test_knows(self):
        self.assertLessEqual(
            {'fence', 'whitespace', 'section', 'file-scope', 'risk-raw'},
            self.documented)
        self.assertNotIn('unexplained', self.documented)


if __name__ == '__main__':
    unittest.main()
