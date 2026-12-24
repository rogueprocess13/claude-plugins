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
    """`(score, requested, logmode, outcome, want, case, target)` per table
    row; `-` reads as '' and a row with no sixth column has case ''.

    The seventh column, `target` (auto-mode-epic-child-merge), is `base` or
    `epic` (`base` when left out). `want` may read `deferred` on an `epic`
    row: the bash paths defer to fleetd, which merges, so fleetd reads it
    as `yes` (`fleetd_want`)."""
    out = []
    for line in TABLE.read_text().splitlines():
        if not line or line.startswith('#'):
            continue
        cells = line.split('\t')
        cells += ['-'] * (7 - len(cells))
        score, req, logmode, outcome, want, case, target = cells[:7]
        out.append(tuple('' if v == '-' else v
                         for v in (score, req, logmode, outcome))
                   + (want, '' if case == '-' else case,
                      'base' if target in ('-', '') else target))
    return out


def fleetd_want(want):
    """What fleetd does for a row: `deferred` (bash defers to fleetd)
    is a merge."""
    return 'yes' if want == 'deferred' else want


# ── The epic fixture of every `epic` row (the table header names it) ──────
EPIC = 'EPIC-1'
EPIC_BRANCH = 'epic/demo'
SHA = '1' * 40
# Cases that need fleetd's control facts (FLEET_CONTROL_FACTS on).
EPIC_CF = ('epic-cf-directive-unverified', 'epic-cf-directive-hold',
           'epic-cf-pr-unverified', 'epic-cf-verified')


def epic_values(case=''):
    """`{branch, integ, base, head, default, prfail, fork}` of an epic
    case."""
    v = {'branch': EPIC_BRANCH, 'integ': EPIC_BRANCH, 'base': EPIC_BRANCH,
         'head': 'feat', 'default': 'main', 'prfail': False, 'fork': False}
    if case == 'epic-base-unreadable':
        v['prfail'] = True
    elif case == 'epic-pr-into-base':
        v['base'] = 'main'
    elif case == 'epic-log-differs':
        v['integ'] = 'epic/other'
    elif case == 'epic-not-epic-prefix':
        v.update(branch='feature/demo', integ='feature/demo',
                 base='feature/demo')
    elif case == 'epic-is-default-branch':
        v['default'] = EPIC_BRANCH
    elif case == 'epic-integration-head':
        v['head'] = EPIC_BRANCH
    elif case == 'epic-fork-head':
        v['fork'] = True
    return v


def write_epic_manifest(repos_root, case=''):
    """The epic manifest of an `epic` row under `repos_root`."""
    folder = (Path(repos_root) / '.ticket-auto' / 'initiatives' / EPIC
              / 'epic')
    folder.mkdir(parents=True, exist_ok=True)
    (folder / 'manifest.json').write_text(json.dumps(
        {'branch': epic_values(case)['branch'], 'merge_policy': 'manual',
         'uat_policy': 'epic', 'children': ['TEST-7']}) + '\n')


def epic_pr_view(case, args):
    """What `gh pr view` answers for an `epic` row (`args` as given to
    gh); None for a failed read."""
    v = epic_values(case)
    if v['prfail']:
        return None
    base = 'main' if '--repo' in args and 'acme/api' in args else v['base']
    return json.dumps({'headRefName': v['head'], 'state': 'OPEN',
                       'baseRefName': base, 'isCrossRepository': v['fork'],
                       'headRefOid': SHA})


def epic_repo_view(case):
    return json.dumps({'defaultBranchRef': {
        'name': epic_values(case)['default']}})


def epic_control_facts(case):
    """fleetd's facts for an `epic-cf-*` row, as `merge_facts` gives them."""
    state = ('unverified' if case == 'epic-cf-directive-unverified'
             else 'verified')
    return {
        'mode': 'auto', 'class': 'complex', 'outcomes': ['Hard'],
        'branch': {'ticket': 'feat', 'base': EPIC_BRANCH,
                   'integration': EPIC_BRANCH},
        'prs_verified': ([('acme/app', 99)]
                         if case == 'epic-cf-pr-unverified'
                         else [('acme/app', 12), ('acme/app', 99)]),
        'pr_settled': {},
        'directive': {'state': state, 'merge_policy': 'manual',
                      'uat_policy': 'epic',
                      'integration': EPIC_BRANCH if state == 'verified'
                      else '',
                      'confirmed': False, 'epic': EPIC, 'parent': EPIC}}


# The `META|pr-created` records of the multi-repository cases, in log order.
PR_CREATED = {
    # Not in the table: one pull request with its repository recorded.
    'one-repo': ((12, 'acme/web'),),
    'multi-repo': ((7, 'acme/api'), (12, 'acme/web')),
    'multi-repo-older': ((12, 'acme/web'), (7, 'acme/api')),
    'multi-repo-none': ((7, 'acme/api'), (9, 'acme/web')),
    'multi-repo-same-number': ((12, 'acme/api'), (12, 'acme/web')),
    'epic-multi-repo-one-base': ((7, 'acme/api'), (12, 'acme/web')),
    # The `epic-cf-*` rows: the pull request's repository is recorded.
    'epic-cf-directive-unverified': ((12, 'acme/app'),),
    'epic-cf-directive-hold': ((12, 'acme/app'),),
    'epic-cf-pr-unverified': ((12, 'acme/app'),),
    'epic-cf-verified': ((12, 'acme/app'),),
}
# The cases with a set of pull requests to merge (#1075).
MERGE_SET = ('multi-repo', 'multi-repo-older')
# The cases whose review records each pull request of the set.
REVIEWED_SET = MERGE_SET + ('epic-multi-repo-one-base',)
REPO_UNKNOWN = ('multi-repo-none', 'multi-repo-same-number')


def head_lines(logmode, outcome, case='', target='base'):
    """The lines of one row written before the review is spawned."""
    lines = []
    if logmode:
        lines.append(f'{TS}0Z|META|autonomy|info|{logmode}')
    # `A>B` in the table: label A, then label B.
    for label in filter(None, outcome.split('>')):
        lines.append(f'{TS}0Z|META|outcome-label|info|{label}')
    if target == 'epic':
        v = epic_values(case)
        lines.append(
            f'{TS}0Z|META|branch-context|info|base={v["branch"]};'
            f'integration={v["integ"]};source=epic-directive;ticket=feat;'
            f'uat-policy=epic;merge-policy=manual')
    elif case != 'no-branch':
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
            if case in REVIEWED_SET] + [
        f'{TS}1Z|PR-REVIEW|checkout-pr|done|12']


def log_lines(logmode, outcome, case='', review=True, bracket=True,
              target='base'):
    """The fixture log of one row, as a list of lines. With `review=False`
    it ends where the review agent returned: no anchor, result or terminal.
    With `bracket=False` the `PR-REVIEW|pr-review|waiting|` line is left
    out, for a caller whose bracket fleetd itself opens (#1012): use
    `head_lines`, the spawn, then `agent_lines` there."""
    lines = head_lines(logmode, outcome, case, target)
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
