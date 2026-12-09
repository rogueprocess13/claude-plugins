"""The ticket env file's grammar, on fleetd's side.

`phase_dispatch._parse_env_file` and the pipeline's `ticket_env_read`
(`lib/ticket-tmp.sh`) read the same file as text: only a line of the shape
`export NAME="value"` counts, and a backslash before one of `\\ " $` or a
backtick is dropped. The shared table
`ticket-auto-pipeline/lib/tests/fixtures/env-file-cases.tsv` is run here and
by `lib/tests/test-kv-read.sh`, so the two readers give the same value for
every row (control-trust-audit, slice S5).

Neither reader runs anything in the file. That is "not executed", not
"trusted": the values are still what the writer chose.
"""
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import phase_dispatch  # noqa: E402

REPO = Path(__file__).resolve().parent.parent.parent.parent
CASES = (REPO / 'ticket-auto-pipeline' / 'lib' / 'tests' / 'fixtures'
         / 'env-file-cases.tsv')
ESCAPES = {'\\': '\\', 't': '\t', 'n': '\n', 'r': '\r'}


def unescape(text):
    """The table's printf %b escapes: \\\\ \\t \\n \\r."""
    out = []
    i = 0
    while i < len(text):
        if text[i] == '\\' and i + 1 < len(text) and text[i + 1] in ESCAPES:
            out.append(ESCAPES[text[i + 1]])
            i += 2
        else:
            out.append(text[i])
            i += 1
    return ''.join(out)


def load_cases():
    rows = []
    for line in CASES.read_text(encoding='utf-8').splitlines():
        if line.strip() and not line.startswith('#'):
            fields = line.split('\t')
            assert len(fields) == 3, line
            rows.append(fields)
    return rows


class TestEnvFileCases(unittest.TestCase):
    def test_table_is_not_empty(self):
        self.assertGreaterEqual(len(load_cases()), 15)

    def test_every_row(self):
        for name, text, want in load_cases():
            with self.subTest(case=name):
                with tempfile.TemporaryDirectory() as tmp:
                    path = Path(tmp) / 'env.sh'
                    # printf '%b\n' in the bash test: one trailing newline.
                    path.write_bytes(
                        (unescape(text) + '\n').encode('utf-8'))
                    got = phase_dispatch._parse_env_file(str(path))
                if want == 'absent':
                    self.assertNotIn('V', got)
                else:
                    self.assertTrue(want.startswith('set:'), want)
                    self.assertEqual(got.get('V'), unescape(want[4:]))


if __name__ == '__main__':
    unittest.main()
