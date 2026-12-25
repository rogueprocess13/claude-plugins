"""Lines written after a ticket's `completed:` outcome line: the shared table.

`ticket-auto-pipeline/lib/tests/fixtures/terminal-rule/table.tsv` states, per
row, whether the outcome still decides for fleet's terminal classifier and
for the pipeline's `ticket_pipeline_merge_state`. This test runs the `fleet`
column through fleetd's `_TerminalDecisionScan`; the two bash readers run
the same table in `ticket-auto-pipeline/lib/tests/test-terminal-rule.sh`.
The rows where the two columns differ are stated in the table's header.
"""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import supervisor as sup  # noqa: E402

TABLE = (Path(__file__).resolve().parent.parent.parent.parent
         / 'ticket-auto-pipeline' / 'lib' / 'tests' / 'fixtures'
         / 'terminal-rule' / 'table.tsv')


def _rows():
    rows = []
    for raw in TABLE.read_text(encoding='utf-8').splitlines():
        if not raw or raw.startswith('#'):
            continue
        name, fleet, merge, lines = raw.split('\t')
        rows.append((name, fleet, merge, [
            f'2026-12-01T10:{i:02d}:00Z|{line}'
            for i, line in enumerate(lines.split(' ;; '), 1)]))
    return rows


class TestTerminalRuleTable(unittest.TestCase):

    def test_table_has_rows(self):
        rows = _rows()
        self.assertGreaterEqual(len(rows), 12)
        self.assertGreaterEqual(
            sum(1 for _n, fleet, merge, _l in rows if fleet != merge), 5)

    def test_fleet_column(self):
        for name, fleet, _merge, lines in _rows():
            with self.subTest(name=name):
                scan = sup._TerminalDecisionScan()
                for line in lines:
                    scan.feed(line)
                last_outcome = [x for x in lines if '|META|outcome|' in x][-1]
                state = 'stands' if scan.decision() == last_outcome else 'void'
                self.assertEqual(state, fleet)

    def test_merge_column_differs_only_without_a_new_run(self):
        """The merge reader is looser than fleet only on rows with no
        `META|run-id` after the last completed outcome."""
        for name, fleet, merge, lines in _rows():
            if fleet == merge:
                continue
            with self.subTest(name=name):
                outcomes = [i for i, x in enumerate(lines)
                            if '|META|outcome|' in x]
                last = outcomes[-1]
                if 'completed:' in lines[last]:
                    self.assertEqual((fleet, merge), ('void', 'stands'))
                    self.assertFalse(
                        any('|META|run-id|' in x for x in lines[last + 1:]))
                else:
                    self.assertEqual((fleet, merge), ('stands', 'void'))


if __name__ == '__main__':
    unittest.main()
