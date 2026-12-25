"""
Repositories whose branches are environments (environment-branches, design
D3; interface contract section 2).

The Python twin of ticket-auto-pipeline's `lib/env-branches.sh`. Both read
`REPO_ENV_BRANCHES` (`repo=work:env2[:env3...][,repo=...]`, 2 to 8 branches
per repo, the first is the repo's work branch) and give one branch per repo
for a ticket, first match wins:

  1. source == 'flag' (and a base): the flag's branch, `base`.
  2. the repo is listed, `env` is set and in the repo's list: `env`.
  3. the repo is listed: its work branch.
  4. otherwise: `base` ('' where bash gives rc 2).

`tests/test_env_branches_parity.py` runs both on every row of
`ticket-auto-pipeline/lib/tests/fixtures/env-branches/{table,parse}.tsv`,
warning texts included.

No I/O here: the caller passes the value (from its own environment) and the
branch record's fields.
"""

import re

_REPO_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]*$')
_BRANCH_RE = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._/-]*$')


def _branch_ok(b):
    if not b or not _BRANCH_RE.match(b):
        return False
    if '..' in b or '//' in b or b.endswith('/') or b.endswith('.lock') or '@{' in b:
        return False
    return True


def _lower(text):
    # ASCII only, as bash's `tr 'A-Z' 'a-z'` under LC_ALL=C.
    return ''.join(chr(ord(c) + 32) if 'A' <= c <= 'Z' else c for c in text)


def _warning(entry, reason):
    return "env-branches: REPO_ENV_BRANCHES entry '%s' ignored: %s" % (entry[:80], reason)


def _strip(text):
    # bash's [:space:] in the C locale.
    return text.strip(' \t\n\r\f\v')


def parse(value):
    """(table, warnings): table maps a lower-case repo to its branches."""
    table = {}
    warnings = []
    for entry in (value or '').split(','):
        entry = _strip(entry)
        if not entry:
            continue
        reason = ''
        if '=' not in entry:
            reason = "no '='"
        else:
            repo, rest = entry.split('=', 1)
            if not repo:
                reason = 'empty repo name'
            elif not _REPO_RE.match(repo):
                reason = 'bad repo name'
            else:
                branches = rest.split(':') if rest else []
                if len(branches) < 2:
                    reason = 'fewer than 2 branches'
                elif len(branches) > 8:
                    reason = 'more than 8 branches'
                else:
                    seen = set()
                    for b in branches:
                        if not _branch_ok(b):
                            reason = "bad branch name '%s'" % b
                            break
                        if b in seen:
                            reason = "duplicate branch '%s'" % b
                            break
                        seen.add(b)
                if not reason:
                    key = _lower(repo)
                    if key in table:
                        reason = 'repo listed twice'
                    else:
                        table[key] = tuple(branches)
        if reason:
            warnings.append(_warning(entry, reason))
    return table, warnings


def repo_slug(text):
    """Last path component, a trailing '.git' removed, lower case."""
    s = (text or '').rstrip('/')
    s = s.rsplit('/', 1)[-1]
    if s.endswith('.git'):
        s = s[:-4]
    return _lower(s)


def repo_branch(repo, base, source, env, table):
    """The repo's branch for the ticket; '' where bash gives rc 2."""
    base = base or ''
    if source == 'flag' and base:
        return base
    row = table.get(repo_slug(repo)) if repo_slug(repo) else None
    if row:
        if env and env in row:
            return env
        return row[0]
    return base


def allowed_bases(repo, base, integration, source, env, table):
    """The bases a pull request of the ticket in `repo` may have.

    `source` and `env` None: a branch record with no `ext` (an older log), so
    both are unknown and a listed repo also allows `base`.
    """
    out = set()
    b = repo_branch(repo, base, source, env, table)
    if b:
        out.add(b)
    listed = bool(repo_slug(repo)) and repo_slug(repo) in table
    if not listed and integration:
        out.add(integration)
    if listed and source is None and env is None and base:
        out.add(base)
    return out
