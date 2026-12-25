"""
Parity of the two environment-branch lookups (environment-branches, contract
section 2): ticket-auto-pipeline's `lib/env-branches.sh` and
`fleetd/env_branches.py` must give the same branch on every row of
`lib/tests/fixtures/env-branches/table.tsv` and the same table and warnings
(text included) on every row of `parse.tsv`. The bash test
`lib/tests/test-env-branches.sh` runs the same rows against the fixture's
expected column; this test also runs bash, so the two can never agree with
the fixture and differ from each other.

Run:
    python3 -m pytest fleet-controller/fleetd/tests/test_env_branches_parity.py -v
"""

import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

from fleetd import env_branches  # noqa: E402

FLEET = Path(__file__).resolve().parents[2]
REPO = FLEET.parent
LIB = REPO / 'ticket-auto-pipeline' / 'lib'
FIX = LIB / 'tests' / 'fixtures' / 'env-branches'


def _rows(name):
    out = []
    for line in (FIX / name).read_text().splitlines():
        if not line or line.startswith('#'):
            continue
        out.append(line.split('\t'))
    return out


def _dash(v):
    return '' if v == '-' else v


def _bash(snippet, *args, value=''):
    env = dict(os.environ, LC_ALL='C', REPO_ENV_BRANCHES=value)
    p = subprocess.run(
        ['bash', '-c', 'source "$1/env-branches.sh"; shift; ' + snippet, '_', str(LIB), *args],
        env=env, capture_output=True, text=True, timeout=30)
    return p.returncode, p.stdout, p.stderr


def _normalised(table):
    if not table:
        return '-'
    return ','.join('%s=%s' % (r, ':'.join(table[r])) for r in sorted(table))


class TableParity(unittest.TestCase):
    def test_every_row(self):
        rows = _rows('table.tsv')
        self.assertGreater(len(rows), 20)
        for value, repo, base, source, env, expected in rows:
            value, base, env = _dash(value), _dash(base), _dash(env)
            with self.subTest(value=value, repo=repo, base=base, source=source, env=env):
                table, _ = env_branches.parse(value)
                py = env_branches.repo_branch(repo, base, source, env, table)
                rc, out, _ = _bash('repo_branch_for_ticket "$1" --base "$2" --source "$3" --env "$4"',
                                   repo, base, source, env, value=value)
                bash = out.strip() if rc == 0 else ''
                self.assertIn(rc, (0, 2))
                self.assertEqual(py, bash)
                self.assertEqual(py, _dash(expected))


class ParseParity(unittest.TestCase):
    def test_every_row(self):
        rows = _rows('parse.tsv')
        self.assertGreater(len(rows), 15)
        for value, norm, count in rows:
            value = _dash(value)
            with self.subTest(value=value):
                table, warnings = env_branches.parse(value)
                self.assertEqual(_normalised(table), norm)
                self.assertEqual(len(warnings), int(count))
                rc, out, err = _bash(
                    'env_branches_parse; for r in $ENV_BRANCHES_REPOS; do '
                    'printf "%s=%s\\n" "$r" "$(env_repo_branches "$r" | paste -sd: -)"; done',
                    value=value)
                self.assertEqual(rc, 0)
                bash_norm = ','.join(out.split()) or '-'
                self.assertEqual(bash_norm, norm)
                self.assertEqual([w for w in err.splitlines() if w], warnings)


class Slug(unittest.TestCase):
    def test_slug(self):
        for text in ('/r/Cloud-Config/', 'acme/cloud-config.git', 'cloud-config', 'BOM', ''):
            rc, out, _ = _bash('env_repo_slug "$1"', text)
            self.assertEqual(env_branches.repo_slug(text), out.strip(), text)


class AllowedBases(unittest.TestCase):
    T, _ = env_branches.parse('cloud-config=local:demo:uat')

    def test_listed_repo_work_branch(self):
        self.assertEqual(env_branches.allowed_bases('cloud-config', 'develop', '', 'default', '', self.T),
                         {'local'})

    def test_listed_repo_env(self):
        self.assertEqual(env_branches.allowed_bases('acme/cloud-config', 'develop', '', 'default', 'demo',
                                                    self.T), {'demo'})

    def test_not_listed_with_integration(self):
        self.assertEqual(env_branches.allowed_bases('bom', 'epic/x', 'epic/x', 'epic-directive', '', self.T),
                         {'epic/x'})
        self.assertEqual(env_branches.allowed_bases('bom', 'develop', 'epic/x', 'default', '', self.T),
                         {'develop', 'epic/x'})

    def test_record_without_ext_also_allows_base(self):
        self.assertEqual(env_branches.allowed_bases('cloud-config', 'develop', '', None, None, self.T),
                         {'local', 'develop'})

    def test_flag(self):
        self.assertEqual(env_branches.allowed_bases('cloud-config', 'release/1', 'release/1', 'flag', '',
                                                    self.T), {'release/1'})

    def test_empty_setting_is_today(self):
        t, _ = env_branches.parse('')
        self.assertEqual(env_branches.allowed_bases('cloud-config', 'develop', 'epic/x', 'default', '', t),
                         {'develop', 'epic/x'})


if __name__ == '__main__':
    unittest.main()
