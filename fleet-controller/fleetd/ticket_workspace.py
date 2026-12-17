"""Where a ticket's workspace (`{tid}--slug`) is: one rule for fleetd.

`phase_dispatch` (plan review, post-spawn, the observer contract, the merge
class) and `facts` (notes.md and the plan under control facts) both use it,
so the plan reviewer and the facts recorder never read two different
folders. Standard library only: `facts` may import it, and a cycle with
control facts off loads nothing new.

The rule, as bash `resolve_ticket_dir` finds it (`find -maxdepth 2 -type d`,
which never follows a link) with links refused as under `wz_on`:

- The roots are looked at in order: the tickets root (a worker runs there
  and ticket-setup makes the folder in its working directory), then
  REPOS_ROOT. A root that is '' or not a folder is skipped.
- In one root, every name `{tid}--[a-z0-9-]+` at depth 1 or 2 counts; a
  folder that is a link is never entered.
- A link among the names ends the search with None: no other root is
  looked at. Several names end it with None too. One real folder is the
  answer. No name at all goes on to the next root.

With the two roots the same, or the tickets root unknown, the answer is the
one REPOS_ROOT alone gives.
"""

import os
import re
from pathlib import Path

# The ticket ids `facts` accepts.
_TICKET = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z')


def matches(tid, root_dir):
    """Every path under `root_dir` (depth 1 or 2, links not entered, names
    starting with '.' left out as `Path.glob('*')` leaves them out) named
    `{tid}--[a-z0-9-]+` that is a folder or a link, sorted. A plain file
    of that name is not counted, as `find -type d` does not count it."""
    if not root_dir or not _TICKET.match(tid or ''):
        return []
    pattern = re.compile(rf'{re.escape(tid)}--[a-z0-9-]+\Z', re.IGNORECASE)
    found = []

    def entries(folder):
        try:
            with os.scandir(folder) as it:
                return sorted((e for e in it if not e.name.startswith('.')),
                              key=lambda e: e.name)
        except OSError:
            return []

    # The text of the answer as `str(Path(root) / name)`, as before.
    root_dir = str(Path(root_dir))
    if not os.path.isdir(root_dir):
        return []

    def counted(entry):
        return pattern.match(entry.name) and (
            entry.is_symlink() or entry.is_dir(follow_symlinks=False))

    for entry in entries(root_dir):
        if counted(entry):
            found.append(entry.path)
        if entry.is_dir(follow_symlinks=False):
            for child in entries(entry.path):
                if counted(child):
                    found.append(child.path)
    return sorted(set(found))


def _one(found):
    """(answer, stop): the folder, or None; stop when the search ends."""
    if not found:
        return None, False
    if len(found) == 1 and os.path.isdir(found[0]) \
            and not os.path.islink(found[0]):
        return found[0], True
    return None, True


def locate(tid, tickets_root='', repos_root=''):
    """(workspace, root): the workspace and the root it is in, or
    (None, None)."""
    for root in (tickets_root, repos_root):
        if not root:
            continue
        answer, stop = _one(matches(tid, root))
        if stop:
            return (answer, root) if answer else (None, None)
    return None, None


def resolve(tid, tickets_root='', repos_root=''):
    """The workspace path, or None."""
    return locate(tid, tickets_root, repos_root)[0]
