"""The merge-rule parity table, shared by the tests that ask it.

`ticket-auto-pipeline/lib/tests/fixtures/merge-rule/table.tsv` is asked of
the two bash copies by `lib/tests/test-pr-merge-gate.sh`, of
`orchestration.run_auto_merge` by `test_orchestration.py`, and of the
supervisor's reap path by `test_auto_merge_supervisor.py`. The fixture log
here is the one `_bp_review_lines` builds in the bash test.
"""

import json
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE = (REPO_ROOT / 'ticket-auto-pipeline' / 'lib' / 'tests' / 'fixtures'
         / 'merge-rule' / 'table.tsv')

TS = '2026-10-01T00:00:0'


def rows():
    """`(score, requested, logmode, outcome, want, case)` per table row;
    `-` reads as '' and a row with no sixth column has case ''.

    The seventh column, `target` (auto-mode-epic-child-merge), is `base` or
    `epic`. The `epic` rows are left out until fleetd has the epic-child
    rule (that change's slice 2), which then reads them too."""
    out = []
    for line in TABLE.read_text().splitlines():
        if not line or line.startswith('#'):
            continue
        cells = line.split('\t')
        cells += ['-'] * (7 - len(cells))
        if cells[6] == 'epic':
            continue
        score, req, logmode, outcome, want, case = cells[:6]
        out.append(tuple('' if v == '-' else v
                         for v in (score, req, logmode, outcome))
                   + (want, '' if case == '-' else case))
    return out


# The `META|pr-created` records of the multi-repository cases, in log order.
PR_CREATED = {
    # Not in the table: one pull request with its repository recorded.
    'one-repo': ((12, 'acme/web'),),
    'multi-repo': ((7, 'acme/api'), (12, 'acme/web')),
    'multi-repo-older': ((12, 'acme/web'), (7, 'acme/api')),
    'multi-repo-none': ((7, 'acme/api'), (9, 'acme/web')),
    'multi-repo-same-number': ((12, 'acme/api'), (12, 'acme/web')),
}
# The cases with a set of pull requests to merge (#1075).
MERGE_SET = ('multi-repo', 'multi-repo-older')
REPO_UNKNOWN = ('multi-repo-none', 'multi-repo-same-number')


def head_lines(logmode, outcome, case=''):
    """The lines of one row written before the review is spawned."""
    lines = []
    if logmode:
        lines.append(f'{TS}0Z|META|autonomy|info|{logmode}')
    # `A>B` in the table: label A, then label B.
    for label in filter(None, outcome.split('>')):
        lines.append(f'{TS}0Z|META|outcome-label|info|{label}')
    if case != 'no-branch':
        lines.append(
            f'{TS}0Z|META|branch-context|info|base=main;integration=;'
            f'source=default;ticket=feat;uat-policy=per-ticket;merge-policy=')
    for number, repo in PR_CREATED.get(case, ()):
        lines.append(f'{TS}0Z|META|pr-created|info|' + json.dumps(
            {'pr': number,
             'url': f'https://github.com/{repo}/pull/{number}',
             'repo': repo}, separators=(',', ':')))
    return lines


def agent_lines(case=''):
    """The lines the review agent itself writes inside its bracket."""
    if case == 'no-pr':
        return []
    # What the review of a set records: commit and base of each.
    return [f'{TS}1Z|META|pr-reviewed|info|{repo}#{number} {number:040d} main'
            for number, repo in PR_CREATED.get(case, ())
            if case in MERGE_SET] + [f'{TS}1Z|PR-REVIEW|checkout-pr|done|12']


def log_lines(logmode, outcome, case='', review=True, bracket=True):
    """The fixture log of one row, as a list of lines. With `review=False`
    it ends where the review agent returned: no anchor, result or terminal.
    With `bracket=False` the `PR-REVIEW|pr-review|waiting|` line is left
    out, for a caller whose bracket fleetd itself opens (#1012): use
    `head_lines`, the spawn, then `agent_lines` there."""
    lines = head_lines(logmode, outcome, case)
    if bracket:
        lines.append(f'{TS}1Z|PR-REVIEW|pr-review|waiting|Agent launched')
    lines += agent_lines(case)
    if not review:
        return lines
    verdict, terminal = 'PASS', 'OK — Verdict: all requirements addressed'
    if case == 'review-warn':
        verdict, terminal = 'WARN', 'WARN — Verdict: changes requested'
    if case != 'review-unparsed':
        lines.append(f'{TS}2Z|META|phase-route-anchor|info|PR-REVIEW '
                     f'attempt=1')
        lines.append(f'{TS}2Z|META|phase-result|info|' + json.dumps(
            {'phase': 'PR-REVIEW', 'claimed_verdict': verdict,
             'parse_status': 'ok'}, separators=(',', ':')))
    lines.append(f'{TS}2Z|PR-REVIEW|pr-review|done|{terminal}')
    return lines


def pr_view_json(case=''):
    """What `gh pr view 12 --json headRefName,state` answers for a row."""
    return json.dumps({'headRefName': 'feat',
                       'state': 'MERGED' if case == 'already-merged'
                       else 'OPEN'})
