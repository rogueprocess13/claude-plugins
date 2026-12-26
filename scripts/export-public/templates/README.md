# ticket-auto-pipeline

A Claude Code plugin that takes one Linear ticket from appraisal to a merged
pull request: it appraises the ticket, writes a plan, implements it, verifies
the result, reviews the pull request and merges it. It stops for a person only
when it has a question it cannot answer, or when the ticket's mode says a
person approves.

This repository holds release @VERSION@. The plugin is in
[`ticket-auto-pipeline/`](ticket-auto-pipeline/); its own
[README](ticket-auto-pipeline/README.md) is the full guide.

## Install

```bash
# Add the marketplace (once)
claude plugin marketplace add willard-pro/ticket-auto-pipeline

# Install the plugin
claude plugin install ticket-auto-pipeline@willard-pro
```

Then, inside Claude Code:

```
/ticket-env-check
```

It lists every environment variable and `CLAUDE.md` field the pipeline needs
and says which are missing. Fix what it reports, then run a ticket:

```
/ticket-auto <ticket-id>
```

## What you need

- Claude Code, `git`, `gh`, `jq`, `python3` and `curl`.
- A Linear API key and a GitHub token with access to your repositories.
- Playwright MCP, for tickets that are verified in a browser.
- Serena MCP and gitnexus, for code navigation and impact checks.
- The `openspec` CLI, for tickets the pipeline classes as complex.

The plugin's README says how to set each of them up.

## Limits

- **One ticket at a time.** One session runs one ticket. Nothing in this
  plugin schedules tickets or runs several for you.
- **A merge you make later is not noticed by itself.** The pipeline checks for
  a merge when a run of that ticket ends. When you merge a pull request by
  hand after the run has ended, record it from the tickets root:

  ```bash
  bash ~/.claude/skills/lib/merge-poll.sh --observe <ticket-id> <owner/repo> <pr-number> logs/runs.jsonl
  ```

- **Notices go to the ticket's log.** A failed tracker update or an
  environment warning is written to the pipeline log and to stderr. Nothing
  sends it to a chat channel.
- **Review before merge is an agent's review.** A project with no required
  checks has only that review before a pipeline merge. Set required checks on
  your repositories.

## How this repository is made

Development happens in a private repository. Each release is copied here as
one commit, tagged with the plugin's version, so this history is one commit
per release. [CHANGELOG.md](CHANGELOG.md) holds the notes of the latest
releases.

Issues are welcome: use the issue template. A pull request is welcome too,
but it cannot be merged here. A maintainer ports an accepted change into the
development repository by hand, and it arrives with the next release.

## Tests

```bash
make lint fmt-check   # shellcheck and shfmt -i 2
make test             # the plugin's own tests
```

`make test` runs every command in `scripts/test-commands.txt`; CI runs the
same list in four shards.

## Licence

Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE). Releases published
before the first release in this repository were "all rights reserved" and
are not covered by this licence.
