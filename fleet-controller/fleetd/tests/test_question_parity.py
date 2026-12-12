"""The shared question table (control-recorded-facts slice 4b, design D3
"Reading bullets", test F11e).

`ticket-auto-pipeline/lib/tests/fixtures/questions/cases.tsv` holds one row
per reading rule: a whole small notes.md (`notes`), one bullet line of it
(`line`), the line's state (`open`, `answered`, `none`) and its normalised
text (empty for `none`). Fields are escaped: `\\n`, `\\t`, `\\r`, `\\\\`.

- The bash counter (`get_open_needs_human_count`, notes-parse.sh) runs on a
  ticket directory holding each row's notes.md alone; its count is the
  expected `open` count, taken at test time and never written in the table.
  `facts.open_count` (the open lines `facts.read_questions` reads) must
  give the same number.
- `facts.question_state(line)` and `facts.normalise_question(line)` are
  checked against the table (the bash side has no such reader).
- The counter is POSIX awk. CI runs gawk; this test also runs it under
  `mawk` and `busybox awk` when present (an `awk` shim first on PATH) and
  prints a note for each that is absent.
"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import facts  # noqa: E402

REPO = Path(__file__).resolve().parents[3]
LIB = REPO / 'ticket-auto-pipeline' / 'lib'
CASES = LIB / 'tests' / 'fixtures' / 'questions' / 'cases.tsv'
STATES = ('open', 'answered', 'none')


def _unescape(text):
    out = []
    i = 0
    while i < len(text):
        ch = text[i]
        if ch == '\\' and i + 1 < len(text):
            nxt = text[i + 1]
            out.append({'n': '\n', 't': '\t', 'r': '\r', '\\': '\\'}.get(
                nxt, '\\' + nxt))
            i += 2
            continue
        out.append(ch)
        i += 1
    return ''.join(out)


def _rows():
    lines = CASES.read_text(encoding='utf-8').splitlines()
    header = lines[0].split('\t')
    assert header == ['notes', 'line', 'state', 'normalised'], header
    rows = []
    for number, raw in enumerate(lines[1:], start=2):
        if not raw:
            continue
        fields = raw.split('\t')
        assert len(fields) == 4, f'cases.tsv line {number}: {len(fields)} fields'
        notes, line, state, norm = (_unescape(f) for f in fields)
        rows.append((number, notes, line, state, norm))
    return rows


def _awk_variants():
    """[(name, PATH prefix or None)]: the system awk, then mawk and busybox
    awk through a shim directory when they are installed."""
    found = [('awk', None)]
    for name, argv in (('mawk', ['mawk']), ('busybox awk', ['busybox', 'awk'])):
        exe = shutil.which(argv[0])
        if exe is None:
            print(f'test_question_parity: {name} not installed, skipped')
            continue
        if argv[0] == 'busybox':
            probe = subprocess.run([exe, 'awk', 'BEGIN{print 1}'],
                                   capture_output=True, text=True)
            if probe.returncode != 0 or probe.stdout.strip() != '1':
                print('test_question_parity: busybox has no awk, skipped')
                continue
        shim = tempfile.mkdtemp(prefix='qparity-awk-')
        script = os.path.join(shim, 'awk')
        with open(script, 'w', encoding='utf-8') as handle:
            handle.write('#!/bin/sh\nexec ' + ' '.join(
                [exe] + argv[1:]) + ' "$@"\n')
        os.chmod(script, 0o755)
        found.append((name, shim))
    return found


def _bash_count(notes, shim):
    with tempfile.TemporaryDirectory() as tdir:
        Path(tdir, 'notes.md').write_bytes(notes.encode('utf-8'))
        env = dict(os.environ)
        if shim:
            env['PATH'] = shim + os.pathsep + env.get('PATH', '')
        proc = subprocess.run(
            ['bash', '-c', 'source "$1" >/dev/null 2>&1 || exit 3; '
             'get_open_needs_human_count "$2"',
             '_', str(LIB / 'notes-parse.sh'), tdir],
            capture_output=True, text=True, env=env, timeout=30)
    out = proc.stdout.strip()
    if proc.returncode != 0 or not out.isdigit():
        raise AssertionError(
            f'counter failed: rc={proc.returncode} out={out!r} '
            f'err={proc.stderr!r}')
    return int(out)


class QuestionParity(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        cls.rows = _rows()
        cls.variants = _awk_variants()

    @classmethod
    def tearDownClass(cls):
        for _name, shim in cls.variants:
            if shim:
                shutil.rmtree(shim, ignore_errors=True)

    def test_table_shape(self):
        self.assertGreaterEqual(len(self.rows), 30)
        for number, notes, line, state, norm in self.rows:
            self.assertIn(state, STATES, f'line {number}')
            self.assertIn(line, notes, f'line {number}: line not in notes')
            if state == 'none':
                self.assertEqual(norm, '', f'line {number}')
            else:
                self.assertNotEqual(norm, '', f'line {number}')

    def test_bash_count_equals_python_open_count(self):
        for name, shim in self.variants:
            for number, notes, line, _state, _norm in self.rows:
                with self.subTest(awk=name, row=number, line=line):
                    expected = _bash_count(notes, shim)
                    self.assertEqual(
                        facts.open_count(notes.encode('utf-8')), expected,
                        f'{name}: bash counts {expected} for row {number}')

    def test_line_state(self):
        for number, _notes, line, state, _norm in self.rows:
            with self.subTest(row=number, line=line):
                self.assertEqual(
                    facts.question_state(line.encode('utf-8')), state)

    def test_normalised_text(self):
        for number, _notes, line, state, norm in self.rows:
            if state == 'none':
                continue
            with self.subTest(row=number, line=line):
                self.assertEqual(facts.normalise_question(line), norm)

    def test_line_read_in_its_notes(self):
        """Every answered row's line sits in an Open Questions section of
        its notes.md, so read_questions gives its normalised text as
        answered (the counter, which counts open lines only, cannot check
        this)."""
        for number, notes, line, state, norm in self.rows:
            if state != 'answered':
                continue
            with self.subTest(row=number, line=line):
                read = facts.read_questions(notes.encode('utf-8'))
                self.assertIn(('answered', norm), read)


if __name__ == '__main__':
    unittest.main()
