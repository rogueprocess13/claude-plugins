"""Parity: the two readers of the reviewed commit (merge-at-reviewed-commit,
design D3).

`reviewed_commit` in `ticket-auto-pipeline/lib/branch-resolve.sh` and
`orchestration.reviewed_commit` must give the same answer on every fixture
log of `lib/tests/fixtures/reviewed-commit/`, and that answer must be the one
`expected.tsv` names. The same holds for "the log has no META|pr-reviewed
line at all" and "the latest review run was made by a pipeline before
0.226.0" (the D1 transition) and for the codes of `merge_reviewed_check`
against `orchestration.reviewed_check`.
"""

import shutil
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import orchestration  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[3]
LIB = REPO_ROOT / 'ticket-auto-pipeline' / 'lib'
FX = LIB / 'tests' / 'fixtures' / 'reviewed-commit'
A = 'a' * 40
B = 'b' * 40


def _rows():
    out = []
    for line in (FX / 'expected.tsv').read_text().splitlines():
        if not line or line.startswith('#'):
            continue
        log, repo, number, want, anyline, old = line.split('\t')
        out.append((log, '' if repo == '-' else repo, number,
                    None if want == '-' else tuple(want.split(' ')),
                    anyline == 'yes', old == 'yes'))
    return out


def _bash(script, *args):
    proc = subprocess.run(
        ['bash', '-c', 'source "$1" >/dev/null 2>&1; shift; ' + script,
         'parity', str(LIB / 'branch-resolve.sh')] + list(args),
        capture_output=True, text=True, timeout=30,
        env={'PATH': '/usr/bin:/bin', 'HOME': '/nonexistent'})
    return proc.returncode, proc.stdout.strip()


@unittest.skipUnless(shutil.which('bash') and shutil.which('jq'),
                     'needs bash and jq')
class TestReviewedCommitParity(unittest.TestCase):

    def test_every_fixture_row(self):
        rows = _rows()
        self.assertGreaterEqual(len(rows), 30)
        for log, repo, number, want, anyline, old in rows:
            path = str(FX / log)
            with self.subTest(log=log, repo=repo, number=number):
                py = orchestration.reviewed_commit(path, repo, number)
                rc, out = _bash('reviewed_commit "$@"', path, repo, number)
                sh = tuple(out.split(' ')) if rc == 0 and out else None
                self.assertEqual(py, want)
                self.assertEqual(sh, want)
                records = orchestration.reviewed_records(path)
                rc, _ = _bash('_merge_reviewed_none "$@"', path)
                self.assertEqual(records['none'], not anyline)
                self.assertEqual(rc == 0, not anyline)
                rc, _ = _bash('_merge_reviewed_old_run "$@"', path)
                self.assertEqual(records['old'], old)
                self.assertEqual(rc == 0, old)

    def test_fleetds_recorder_reads_the_same_records(self):
        # D7: the control facts recorder parses the review run on its own
        # (facts.py imports no orchestration); the same records, in order.
        # One difference, stricter: a number with a leading zero is no
        # record for the recorder (it keeps numbers as integers, and `012`
        # must not become PR 12), so that pull request has no fact and goes
        # back to review.
        from fleetd import facts
        for log in sorted({row[0] for row in _rows()}):
            path = FX / log
            with self.subTest(log=log):
                lines = path.read_text().split('\n')
                want = [(r, int(n), c, b) for r, n, c, b in
                        orchestration.reviewed_records(str(path))['records']
                        if not n.startswith('0')]
                self.assertEqual(facts.reviewed_from_lines(lines), want)

    def test_check_codes(self):
        cases = [
            ('one-record.log', 'acme/app', '12', A, 'main'),
            ('one-record.log', 'acme/app', '12', B, 'main'),
            ('one-record.log', 'acme/app', '12', A, 'develop'),
            ('one-record.log', 'acme/app', '12', '', 'main'),
            ('one-record.log', '', '12', A, 'main'),
            ('before-start.log', 'acme/app', '12', A, 'main'),
            ('other-pr.log', 'acme/app', '12', A, 'main'),
            ('no-line.log', 'acme/app', '12', A, 'main'),
            ('old-run.log', 'acme/app', '12', A, 'main'),
            ('new-run.log', 'acme/app', '12', A, 'main'),
            ('begin-marker.log', 'acme/app', '12', A, 'main'),
            ('version-change-new.log', 'acme/app', '12', A, 'main'),
            ('version-after-run.log', 'acme/app', '12', A, 'main'),
            ('version-unreadable.log', 'acme/app', '12', A, 'main'),
            ('old-open-run.log', 'acme/app', '12', A, 'main'),
            ('old-no-run.log', 'acme/app', '12', A, 'main'),
            ('two-cycles.log', 'acme/app', '12', A, 'main'),
            ('last-wins.log', 'acme/app', '12', 'c' * 40, 'epic/demo'),
        ]
        for log, repo, number, head, base in cases:
            path = str(FX / log)
            with self.subTest(log=log, head=head[:4], base=base):
                inputs = orchestration.MergeInputs(
                    tid='T-1', log_file=path, requested='auto', mode='auto',
                    merge_policy='', integration_branch='',
                    complexity='simple', complex_allowed=False,
                    outcome='Smooth', review_terminal='done|OK',
                    route_verdict='OK', route_source='phase-result',
                    pr_raw=number, ticket_branch='feat', repo=repo,
                    live={'oid': head, 'base': base}, sources={},
                    control=None, epic=None,
                    reviewed=orchestration.reviewed_records(path))
                _, sh = _bash('merge_reviewed_check "$@"', path, repo,
                              number, head, base)
                self.assertEqual(orchestration.reviewed_check(inputs), sh)


if __name__ == '__main__':
    unittest.main()
