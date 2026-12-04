# ticket-planner

Autonomous 11-phase planner that turns business ideas into dependency-ordered planned tickets. Sits upstream of `ticket-auto-pipeline` and `fleet-controller` — plans, then hands off.

## Install

```bash
# Add the marketplace first (one-time)
claude plugin marketplace add willard-pro/claude-plugins

# Install the plugin
claude plugin install ticket-planner@willard-pro-claude-plugins
```

## Quickstart

**1. Set environment variables** in `~/.claude/settings.local.json`:

```json
{
  "env": {
    "LINEAR_API_KEY": "lin_api_...",
    "REPOS_ROOT": "/home/you/repos"
  }
}
```

| Variable | Required | Default | Description |
|----------|----------|---------|-------------|
| `LINEAR_API_KEY` | Yes | — | Linear API authentication token |
| `LINEAR_TEAM_ID` | No | only team | Team to create on. Required when the token sees more than one |
| `REPOS_ROOT` | No | `~/repos` | Root directory for source repositories and initiative state |

**2. Set project fields** in your working directory's `CLAUDE.md`:

```markdown
# CLAUDE.md
REPOS_ROOT: /home/you/repos
```

**3. Verify the downstream pipeline** is installed:

```bash
claude plugin install ticket-auto-pipeline@willard-pro-claude-plugins
```

The planner depends on `planned-ticket-check.sh` from `ticket-auto-pipeline` for ticket validation.

## Usage

From within Claude Code:

```
/ticket-planner plan "Add real-time collaboration to the document editor"
```

Planning is separate from creating. The command above runs the first six phases and
leaves the whole ticket set on disk — proposal, review, consensus, and one spec per
ticket — without touching Linear. Read them, then authorize creation:

```
/ticket-planner resume INIT-42 --create
```

### Modes

| Command | Purpose |
|---------|---------|
| `/ticket-planner plan "<idea>"` | Plan a new initiative — artifacts only, nothing in Linear |
| `/ticket-planner resume <INIT_ID>` | Resume a crashed or paused initiative |
| `/ticket-planner resume <INIT_ID> --create` | Authorize creation and run through to Linear |
| `/ticket-planner status <INIT_ID>` | Show current phase and recent log entries |
| `/ticket-planner replan <INIT_ID>` | Re-plan from feedback (requires `Regenerate` flag) |

### Flags

Accepted by both `plan` and `resume`:

| Flag | Effect |
|------|--------|
| `--create` | **`resume` only.** Authorize Linear creation, then run EpicGen → TicketGen → Refinement → Completed |
| `--shared-branch` | Force a shared-branch directive on the epic regardless of the heuristic |
| `--no-shared-branch` | Suppress the shared-branch directive regardless of the heuristic |
| `--until <Phase>` | Stop the run once `<Phase>` completes |
| `--team <key\|name\|id>` | Linear team to create on (overrides `LINEAR_TEAM_ID`) |
| `--project <name\|id>` | Linear project for the epic and its tickets |
| `--milestone <name\|id>` | Linear project milestone |

Supplying both branch flags together is an error. When neither is supplied, a deterministic bash
heuristic decides: ≥ 3 planned tickets **and** dependency chain depth ≥ 2. The thresholds are
provisional and conservative by design — under-recommending costs one flag, over-recommending
silently changes merge topology.

Every flag is written to the state log as it is parsed and read back from there wherever it is
used. The dispatch loop runs a fresh process per phase, so a flag held in a shell variable would
not reach the phase that needs it.

### What happens

1. The planner initializes a state directory under `$REPOS_ROOT/.ticket-auto/initiatives/{ID}/`
2. Each of the 11 phases runs: Appraisal → Discovery → Architecture → Specify → Review → Consensus → Crosscheck → EpicGen → TicketGen → Refinement → Completed — every one an isolated Claude agent except Crosscheck and Refinement, both deterministic bash (Refinement additionally spawns a `dor-semantic-agent` scan+audit per ticket that needs one)
   - A run halts before Review when Specify could not source a business outcome and wrote `NEEDS_HUMAN_DECISION`. Answer it (`resume --answers`, or edit the Outcome line in proposal.md), or answer `__defer__` to carry the question into the epic unresolved, then resume
   - New initiatives also declare their values (timeouts, retries, rounding, fees) in a `## Parameters` table in proposal.md. A value no source states is asked in the same stop — send the `Suggested:` text back to accept it — and the run may stop once more before Crosscheck if Consensus left one open. Crosscheck then blocks any unit literal in an acceptance criterion that the table does not declare; accept a genuine one with `resume <ID> --accept PARAM_LITERAL@<slug>:"<literal>"`, or every current one with `--accept PARAM_LITERAL@*:"<reason>"`
   - Data ownership (initiatives whose first Specify dispatch ran on 0.38.0 or later): specs declare `## Writes` and `## Reads` tables, and Crosscheck blocks on two specs writing one key in conflicting ways, a read no spec or anchor supplies, two owners of one side effect, or a trigger nobody owns. Reads of a sibling's write become `blocked_by` edges in `artifacts/ownership-edges.json`. The tables never reach ticket bodies
   - AC preconditions (new initiatives only): specs declare a `## Preconditions` table naming the stored state each acceptance criterion starts from, and Crosscheck blocks when the pinned JPA entities or Liquibase XML changelogs definitely forbid that state (for example a criterion that needs a null in a NOT NULL column). Accept a genuine one with `resume <ID> --accept AC_PRECONDITION_UNREACHABLE@<slug>/<key>/<requires>:"<reason>"`. The table never reaches ticket bodies
   - UI foundation (plans with two or more UI specs and no created ticket): the plan has one foundation spec, marked `ui-foundation` on its Labels line, that builds the theme, the shared components and the layout shell, and every UI spec is blocked by it. When the repository already has these parts, one UI spec states `ui-foundation:existing` instead. Crosscheck warns when the answer is missing (`UI_FOUNDATION_MISSING`), given twice (`UI_FOUNDATION_DUPLICATE`) or a UI spec does not wait for the foundation (`UI_FOUNDATION_NOT_BLOCKING`). The warns never block; they are listed under Warnings in `COMPLETED.md`. Cost: every UI ticket waits until the foundation ticket is `Done`
   - Design map: Crosscheck writes a table into `specs/INDEX.md` with one row per UI spec (screen, design files, spec, ticket). The Completed phase fills in the ticket ids and copies the table into `COMPLETED.md`. A screen with no design reference shows as `missing`. See [docs/ticket-planner.md § UI foundation and design map](docs/ticket-planner.md#ui-foundation-and-design-map)
3. `plan` stops after Crosscheck. EpicGen is the first Linear write, and it runs only once `resume --create` has authorized it — the authorization is recorded in the state log, so it survives a crash and a plain `resume` afterwards still proceeds
4. TicketGen creates planned Linear tickets with `## Planner Context` blocks and validated acyclic dependencies, and persists each ticket's body to `planner/body.md`
5. Refinement runs a deterministic Definition-of-Ready check plus a semantic evaluator pass per ticket, then stamps the epic manifest `dispatch=true` once every child has a verdict — fleet-controller auto-dispatches ready children when `FLEET_AUTO_DISPATCH=true`; a not-ready child stays held until its blocking codes are resolved or waived
6. `ticket-auto-pipeline` consumes the planned tickets via its fast-path (skips full investigation for planned tickets with a local ticket manifest)

### Resume after interruption

If the run is interrupted (crash, timeout, manual stop):

```
/ticket-planner resume INIT-42
```

The router re-derives position from the state log and continues from where it left off. Every phase is idempotent — safe to re-enter.

### Headless use

A caller with no terminal answers a stopped run's questions with `resume <INIT_ID> --answers <file>`, and answers a person's question back about the plan with the read-only, sandboxed `lib/planner-artifact-qa.sh`. See [docs/ticket-planner.md § Headless use](docs/ticket-planner.md#headless-use---answers).

## Documentation

| Document | Audience | Content |
|----------|----------|---------|
| [CLAUDE.md](CLAUDE.md) | Claude Code | Plugin architecture, lib reference, known sharp edges |
| [docs/ticket-planner.md](docs/ticket-planner.md) | Maintainers | Full architecture: state machine, contracts, confidence derivation, re-planning |
| [state-log-format.md](state-log-format.md) | Developers | Log schema: format, phases, steps, statuses, integrity guarantees |
| [docs/README.md](docs/README.md) | Everyone | Documentation index |
| [skills/ticket-planner/SKILL.md](skills/ticket-planner/SKILL.md) | Claude Code | Skill procedure: modes, phases, implementation steps |

## Ecosystem

```
Business idea → [ticket-planner] → initiative epic + planned tickets
                                       ↓
                                 [fleet-controller] → dispatch
                                       ↓
                                 [ticket-auto-pipeline] → implement → verify → merge
```

## License

UNLICENSED — proprietary.
