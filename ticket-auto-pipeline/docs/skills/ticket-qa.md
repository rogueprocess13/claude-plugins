# ticket-qa

> Runs one independent QA pass on a bug ticket that already passed VERIFY, with a fresh agent that never saw the fix, then asks the person to label each finding.

## What it does

`ticket-qa` is a trial. VERIFY proves the acceptance criteria, and on bug tickets it adds QA checks, but the agent that plans those has read the plan and the notes. This skill sends a tester who has seen neither. Nothing is automatic: a person starts it, and no part of the pipeline reads its results.

1. `qa-explore.sh prepare` checks the ticket: a bug, last VERIFY passed, browser mode, not running. It copies the ticket text, the navigation page and the knowledge page into a private folder.
2. The agent plans at most 8 checks while the app is still down. `seal` keeps the checklist's hash.
3. `up` starts the stack from the ticket's branch, under the app-stack lock.
4. A new agent runs the sealed checklist in the browser. It has no shell.
5. `done` releases the lock, removes the folder and records the counts.
6. The person labels each finding `new`, `known` or `noise`.

## Trigger

**Slash command:** `/ticket-qa <ID> [--user EMAIL | --no-login]`, `/ticket-qa report`

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID | Argument | Yes |
| `--user EMAIL` | Argument, else the ticket text | When the ticket names no user, or several |
| `--no-login` | Argument, for an app without sign-in | No |
| `UAT_TEST_PASSWORD` | Environment, else `./CLAUDE.md`; never the chat | Unless `--no-login` |
| `LOCAL_URL`, `REPOS_ROOT` | Environment, else `./CLAUDE.md` | Yes |
| `context.md`, the branch in `notes.md`, `{ID}-pipeline.log` | The ticket (read only) | Yes |

## Outputs

In the log folder: `qa-labels.tsv` (append only) and `qa-findings-<run>.md`. Nothing is written to the ticket: no pipeline log line, event, manifest change, comment or pull request change.

## Limits

- It restarts the local stack and resets the ticket's verify worktrees.
- It tests the ticket's branch, not the merged result, and refuses when no repository has the branch.
- It refuses a session that ran `/ticket-auto` in the last 24 hours: the logging hooks would write QA's tool calls into that ticket's logs.
- The agent can read any file the session can read. It is told not to, and it lists what it opened. That list is a report, not a wall.
- A line of the ticket text or the two pages that may hold a password is left out of the agent's copy. This goes by the shape of the line, so a secret that nothing gives away gets through.

## When it ends

After 10 tickets, `report` says whether the numbers support an automatic step: at least 3 findings labelled `new` on at least 2 tickets, and fewer than half of all findings `noise`.
