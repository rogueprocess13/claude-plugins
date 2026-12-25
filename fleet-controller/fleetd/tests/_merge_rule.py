"""The merge-rule parity table, shared by the tests that ask it.

`ticket-auto-pipeline/lib/tests/fixtures/merge-rule/table.tsv` is asked of
the two bash copies by `lib/tests/test-pr-merge-gate.sh`, of
`orchestration.run_auto_merge` by `test_orchestration.py`, and of the
supervisor's reap path by `test_auto_merge_supervisor.py`. The fixture log
here is the one `_bp_review_lines` builds in the bash test.
"""

import json
import shutil
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent.parent.parent
TABLE = (REPO_ROOT / 'ticket-auto-pipeline' / 'lib' / 'tests' / 'fixtures'
         / 'merge-rule' / 'table.tsv')

TS = '2026-10-01T00:00:0'


def rows():
    """`(score, requested, logmode, outcome, want, case, target, reviewed)`
    per table row; `-` reads as '' and a row with no sixth column has case
    ''.

    The eighth column, `reviewed` (merge-at-reviewed-commit, D8), is what
    the review recorded against what GitHub answers (`match` when left
    out); `want` may then read `rereview` (no merge, the code sends the
    ticket back to review) or `yes-warn` (a merge plus `REVIEWED_WARN_LINE`).

    The seventh column, `target` (auto-mode-epic-child-merge), is `base` or
    `epic` (`base` when left out). `want` may read `deferred` on an `epic`
    row: the bash paths defer to fleetd, which merges, so fleetd reads it
    as `yes` (`fleetd_want`)."""
    out = []
    for line in TABLE.read_text().splitlines():
        if not line or line.startswith('#'):
            continue
        cells = line.split('\t')
        cells += ['-'] * (8 - len(cells))
        score, req, logmode, outcome, want, case, target, reviewed = \
            cells[:8]
        out.append(tuple('' if v == '-' else v
                         for v in (score, req, logmode, outcome))
                   + (want, '' if case == '-' else case,
                      'base' if target in ('-', '') else target,
                      'match' if reviewed in ('-', '') else reviewed))
    return out


def fleetd_want(want):
    """What fleetd does for a row: `deferred` (bash defers to fleetd)
    is a merge."""
    return 'yes' if want == 'deferred' else want


def merges(want):
    """True when the row's merge call is made (`yes`, `yes-warn`)."""
    return fleetd_want(want) in ('yes', 'yes-warn')


def oid(number):
    """The head commit GitHub answers for pull request `number` in every
    harness: `printf '%040d' <number>` (the supervisor test's gh stub)."""
    return '%040d' % int(number)


# ── The epic fixture of every `epic` row (the table header names it) ──────
EPIC = 'EPIC-1'
EPIC_BRANCH = 'epic/demo'
SHA = oid(12)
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
                      'confirmed': False, 'epic': EPIC, 'parent': EPIC},
        # fleetd's own read at the review (merge-at-reviewed-commit, D7).
        'reviewed': [['acme/app', 12, SHA, EPIC_BRANCH]]}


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


# environment-branches (owner decision Q2): the `env-*` case rows end the
# branch-context line with an `env=` field, as `_bp_env_ctx` and the epic
# rows of the bash test write it.
ENV_FIELD = {'env-ticket': ';env=demo', 'env-empty': ';env='}
ENV_REASON = 'environment ticket (env=demo) requires human merge'
# `env-manifest`: the ticket manifest's `env` is demo, the log has no `env`
# field. `env-unreadable`: the manifest is there and is not JSON. Both are
# written under the initiative `_envtest`, which no other row uses.
ENV_REASONS = {
    'env-ticket': ENV_REASON,
    'env-manifest': ENV_REASON,
    'env-unreadable': 'environment ticket (env=unreadable) requires human '
                      'merge',
}
ENV_INIT = '_envtest'


def write_env(case, repos_root, tid='TEST-7'):
    """The ticket manifest of an `env-manifest` or `env-unreadable` row, as
    `_bp_env_files` writes it in the bash test; any other row: none (one an
    earlier row wrote is removed)."""
    import shutil
    base = Path(repos_root) / '.ticket-auto' / 'initiatives'
    idx = base / '_index' / f'{tid}.initiative'
    if idx.is_file() and idx.read_text().strip() == ENV_INIT:
        idx.unlink()
    shutil.rmtree(base / ENV_INIT, ignore_errors=True)
    if case not in ('env-manifest', 'env-unreadable'):
        return
    idx.parent.mkdir(parents=True, exist_ok=True)
    idx.write_text(ENV_INIT + '\n')
    manifest = base / ENV_INIT / 'tickets' / tid / 'planner' / 'manifest.json'
    manifest.parent.mkdir(parents=True, exist_ok=True)
    manifest.write_text('{"id": "%s", "env": "demo"}\n' % tid
                        if case == 'env-manifest' else '{"id": \n')


def head_lines(logmode, outcome, case='', target='base'):
    """The lines of one row written before the review is spawned."""
    lines = []
    if logmode:
        lines.append(f'{TS}0Z|META|autonomy|info|{logmode}')
    # `A>B` in the table: label A, then label B; `\r` (two characters)
    # is a carriage return.
    for label in filter(None, outcome.split('>')):
        label = label.replace('\\r', '\r')
        lines.append(f'{TS}0Z|META|outcome-label|info|{label}')
    env = ENV_FIELD.get(case, '')
    if target == 'epic':
        v = epic_values(case)
        lines.append(
            f'{TS}0Z|META|branch-context|info|base={v["branch"]};'
            f'integration={v["integ"]};source=epic-directive;ticket=feat;'
            f'uat-policy=epic;merge-policy=manual' + env)
    elif case != 'no-branch':
        lines.append(
            f'{TS}0Z|META|branch-context|info|base=main;integration=;'
            f'source=default;ticket=feat;uat-policy=per-ticket;merge-policy='
            + env)
    for number, repo in PR_CREATED.get(case, ()):
        lines.append(f'{TS}0Z|META|pr-created|info|' + json.dumps(
            {'pr': number,
             'url': f'https://github.com/{repo}/pull/{number}',
             'repo': repo}, separators=(',', ':')))
    return lines


OTHER_SHA = '2' * 40


def agent_lines(case='', reviewed='match', target='base'):
    """The lines the review agent itself writes inside its bracket: Step
    3's `find-pr|start` (the start of the review run reviewed_commit reads),
    the `META|pr-reviewed` records the `reviewed` column says, and the
    checkout line."""
    if case == 'no-pr':
        return []
    base = EPIC_BRANCH if target == 'epic' else 'main'
    start = f'{TS}1Z|PR-REVIEW|find-pr|start|Finding PR'
    if case in REVIEWED_SET:
        # What the review of a set records: commit and base of each; on a
        # `moved` row acme/api #7 was reviewed at another commit.
        records = [f'{TS}1Z|META|pr-reviewed|info|{repo}#{number} '
                   f'{OTHER_SHA if reviewed == "moved" and number == 7 else oid(number)}'
                   f' main' for number, repo in PR_CREATED.get(case, ())]
        return [start] + records + [f'{TS}1Z|PR-REVIEW|checkout-pr|done|12']
    # The repository of a case's one recorded pull request (`one-repo`:
    # acme/web), else acme/app.
    created = PR_CREATED.get(case, ())
    repo = created[0][1] if len(created) == 1 else 'acme/app'
    one = {'match': f'{repo}#12 {SHA} {base}',
           'moved': f'{repo}#12 {OTHER_SHA} {base}',
           'base-moved': f'{repo}#12 {SHA} other',
           'other-pr': f'{repo}#13 {SHA} {base}',
           'head-unreadable': f'{repo}#12 {SHA} {base}'}.get(reviewed)
    lines = []
    # The version of the pipeline that ran the review (D1 option A: only a
    # run made before 0.226.0 with no record merges with the warn line).
    version = {'none-old': '0.225.4', 'none-new': '0.226.0'}.get(reviewed)
    if version:
        lines.append(f'{TS}0Z|META|version|info|{{"ticket_auto":"{version}"}}')
    if reviewed == 'earlier-review':
        lines.append(f'{TS}0Z|META|pr-reviewed|info|acme/app#12 {SHA} {base}')
    lines.append(start)
    if one:
        lines.append(f'{TS}1Z|META|pr-reviewed|info|{one}')
    return lines + [f'{TS}1Z|PR-REVIEW|checkout-pr|done|12']


def log_lines(logmode, outcome, case='', review=True, bracket=True,
              target='base', reviewed='match'):
    """The fixture log of one row, as a list of lines. With `review=False`
    it ends where the review agent returned: no anchor, result or terminal.
    With `bracket=False` the `PR-REVIEW|pr-review|waiting|` line is left
    out, for a caller whose bracket fleetd itself opens (#1012): use
    `head_lines`, the spawn, then `agent_lines` there."""
    lines = head_lines(logmode, outcome, case, target)
    if bracket:
        lines.append(f'{TS}1Z|PR-REVIEW|pr-review|waiting|Agent launched')
    lines += agent_lines(case, reviewed, target)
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


def pr_view_json(case='', args=(), reviewed='match'):
    """What `gh pr view <n> --json headRefName,state,baseRefName,headRefOid`
    answers for a row (`args` as given to gh: the number is `args[2]`): no
    head commit on a `head-unreadable` row."""
    number = args[2] if len(args) > 2 and str(args[2]).isdigit() else 12
    data = {'headRefName': 'feat', 'baseRefName': 'main',
            'state': 'MERGED' if case == 'already-merged' else 'OPEN'}
    if reviewed != 'head-unreadable':
        data['headRefOid'] = oid(number)
    return json.dumps(data)


# agent-assumed-questions D7 (option A): the `assumed-*` case rows (the
# table's header), as `_bp_assumed_files` writes them in the bash test.
ASSUMED = ('assumed-ac', 'assumed-none', 'assumed-notes-ac',
           'assumed-unreadable', 'assumed-two-folders')
_ASSUMED_ITEM = ('- [agent-assumed] One line? **Decision:** one line. '
                 '**Basis:** "the footer component and its test" (Scope). '
                 '**AC change:**')


def _recorded(ac):
    return json.dumps({'seq': 1, 'tid': 'TEST-7',
                       'event': 'assumption-recorded',
                       'data': {'key': '0123456789ab', 'ac': ac,
                                'source': 'Scope'}}) + '\n'


def write_assumed(case, log_dir, ticket_dir):
    """The outbox beside the log and the notes.md item of an `assumed-*`
    row. Any other case: the outbox an earlier row left is removed, and
    nothing is written."""
    box = Path(log_dir) / 'TEST-7-outbox.jsonl'
    if box.is_dir() and not box.is_symlink():
        shutil.rmtree(box)
    elif box.exists() or box.is_symlink():
        box.unlink()
    other = Path(ticket_dir).parent / 'TEST-7--other'
    if other.is_dir():
        shutil.rmtree(other)
    if case not in ASSUMED:
        return
    if case == 'assumed-unreadable':
        box.mkdir()
        return
    if case == 'assumed-two-folders':
        Path(ticket_dir).mkdir(parents=True, exist_ok=True)
        other.mkdir()
        return
    notes = Path(ticket_dir) / 'notes.md'
    notes.parent.mkdir(parents=True, exist_ok=True)
    text = notes.read_text() if notes.exists() else ''
    item = {'assumed-ac': ' AC 1 reads: "One line."',
            'assumed-none': ' none',
            'assumed-notes-ac': ' AC 2 reads: "One line."'}[case]
    notes.write_text(text + '\n## Open Questions\n' + _ASSUMED_ITEM + item
                     + '\n')
    if case == 'assumed-ac':
        box.write_text(_recorded('1'))
    elif case == 'assumed-none':
        box.write_text(_recorded('-'))


def assumed_reason(case):
    """The reason text a `no` row of an `assumed-*` case logs."""
    if case in ('assumed-unreadable', 'assumed-two-folders'):
        return 'assumption-changed-ac: the assumptions could not be read'
    n = '2' if case == 'assumed-notes-ac' else '1'
    return f'assumption-changed-ac: acceptance criteria {n} changed'
