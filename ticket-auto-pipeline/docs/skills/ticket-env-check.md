# ticket-env-check

> Validates all environment variables and CLAUDE.md fields required by the ticket-auto-pipeline. Run after first install or when pipeline commands fail with auth/configuration errors.

## What it does

`ticket-env-check` is the setup diagnostic skill. It runs `validate-env.sh` to verify that every required secret and project configuration field is present and well-formed: `LINEAR_API_KEY`, `GITHUB_PERSONAL_ACCESS_TOKEN`, and CLAUDE.md fields (`REPOS_ROOT`, `LOCAL_URL`, `UAT_URL`, and optional `BE_TEST_CMD`, `SLACK_CHANNEL`, `WIKI_ROOT`). It prints a pass/fail table and exits non-zero if any required item is missing — giving the user a clear fix list before attempting a full pipeline run.

### Settings rows and `CLAUDE_MD_SPLIT`

The `DESIGN_ROOT`, `RECORD_*`, `FAST_PATH_CONFIDENCE_THRESHOLD` and
`PR_REVIEW_FIX_SEVERITY` rows show the value a ticket run uses. They are read
the way a run reads them (`claude_md_setting` in `lib/claude-md-field.sh`):
the environment, then the generated part of a generated tickets `CLAUDE.md`
(one written by the workspace generator, with a valid marker line), then
`$REPOS_ROOT/CLAUDE.md`, where `REPOS_ROOT` is the real one (the environment,
else this project's `CLAUDE.md`). A relative `DESIGN_ROOT` is taken under that
`REPOS_ROOT`, as at run time. Before 0.223.13 these rows read the tickets
folder's `CLAUDE.md`, which a run does not read when the tickets folder is not
`REPOS_ROOT`.

A `CLAUDE_MD_SPLIT` warn row names a key that the tickets `CLAUDE.md` declares
with another value than the one a run uses, or that a run does not read (for
example a key only in the tail of a generated file), and the two files. It
never shows a value and never changes the exit code.

### `WORKSPACE_CLAUDE_MD`

Printed only when the wiki has `core/workspace.json` (the workspace
generator, `docs/workspace-claude-md.md`); a workspace without `core/` sees no
new row. The row takes the state from `workspace-claude-md.sh preview` and
computes no hash itself. It is `ok` for `current` and `warn` for every other
state (`approval-pending`, `stale`, `hand-edited`, `refused` with its code),
and also when the template is not one the plugin shipped, when a setting sits
after the marker line (not part of the approval), when `core/` has changes not
committed in the wiki, or when `jq` is missing. It is never `missing` and
never changes the exit code. A `warn` note names the command a person runs:
`bash ~/.claude/skills/lib/workspace-claude-md.sh render` in the tickets
folder, or the dashboard in a managed deployment. The wiki is the run's own
`WIKI_ROOT` (`claude_md_setting`: environment, generated part,
`$REPOS_ROOT/CLAUDE.md`, never the tail), else `REPOS_ROOT/wiki`. The `core/`
check runs `git status` through `control_git` (no hook or file-monitor
program runs, a filter is not read) and only in the wiki's own repository;
when it cannot read, the note says so.

## Trigger

**Slash command:** `/ticket-env-check`

**Natural language:** "check env", "validate pipeline config", "ticket-env-check"

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| `LINEAR_API_KEY` | Environment variable | Yes |
| `GITHUB_PERSONAL_ACCESS_TOKEN` | Environment variable | Yes |
| `REPOS_ROOT` | CLAUDE.md field | Yes |
| `LOCAL_URL` | CLAUDE.md field | Yes |
| `UAT_URL` | CLAUDE.md field | Yes |
| `BE_TEST_CMD` | CLAUDE.md field | No |
| `SLACK_CHANNEL` | CLAUDE.md field | No |
| `WIKI_ROOT` | CLAUDE.md field | No |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Validation report | Stdout | Pass/fail table per required item |
| Exit code | Process | Non-zero if any required item is missing |

## How it works

```mermaid
flowchart TD
    A([Start]) --> B[Run validate-env.sh]
    B --> C[Check LINEAR_API_KEY\nenv var present?]
    C --> D[Check GITHUB token\nenv var present?]
    D --> E[Read CLAUDE.md\nfrom project root]
    E --> F[Check REPOS_ROOT\nLOCAL_URL, UAT_URL]
    F --> G[Check optional fields\nBE_TEST_CMD, WIKI_ROOT]
    G --> H{Any failures?}
    H -- none --> I[Print ✓ all clear]
    H -- yes --> J[Print ✗ fail table\nwith fix instructions]
    I --> K([Exit 0])
    J --> L([Exit 1])
```

## Related skills

- [`/ticket-auto`](ticket-auto.md) — runs validate-env internally as its first guard
