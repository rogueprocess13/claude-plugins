# willard-pro/claude-plugins

Claude Code plugin marketplace — an autonomous ticket pipeline that takes work from *business idea* to *merged pull request*, plus the tooling around it.

**New here?** Read [Which plugin do I need?](#which-plugin-do-i-need), then follow [Getting started](#getting-started) and [Your first run](#your-first-run).

---

## What's here

Four installable plugins. Install only what you need — they work standalone and compose when combined.

| Plugin | Version | What it does |
|--------|---------|--------------|
| [`ticket-auto-pipeline`](ticket-auto-pipeline/README.md) | 0.230.13 | **The core.** Takes a Linear ticket and appraises, implements, verifies, and merges it with zero user input. 20+ slash commands, state-machine flow control, deterministic safety gates. |
| [`ticket-planner`](ticket-planner/README.md) | 0.97.3 | **Upstream of the core.** Turns a one-sentence business idea into dependency-ordered, ready-to-execute tickets across 11 planning phases. Supports grill-me validated intent files as optional pre-flight gate. |
| [`fleet-controller`](fleet-controller/README.md) | 0.146.13 | **Above the core.** Dispatches planned tickets, monitors every running pipeline via 19 detection engines, kills and restarts stuck runs, feeds results back to the planner. Bash-only. |
| [`grill-me`](grill-me/README.md) | 0.9.1 | **Before the core.** Pre-work readiness gate — assesses ideas against profile-driven dimensions, asks ranked clarification questions, and produces tamper-evident sealed Validated Business Intent documents. |

---

## Which plugin do I need?

| Your goal | Install | Then run |
|-----------|---------|----------|
| "I have a Linear ticket. Implement it for me." | `ticket-auto-pipeline` | `/ticket-auto CRE-47` |
| "I have an idea. Break it into tickets for me." | `ticket-planner` + `ticket-auto-pipeline` | `/ticket-planner plan "..."` |
| "I have an idea — but is it ready to plan?" | `grill-me` | `/grill-me "..."` |
| "Run many tickets at once, unattended, and recover from failures." | all three above | `fleetd` with `FLEETD_SPAWN_ENABLED=1` |

**Most people start with `ticket-auto-pipeline` alone**, run a few tickets by hand, and add the planner and fleet controller once they trust it.

> `ticket-planner` and `fleet-controller` both depend on libraries from `ticket-auto-pipeline`. Install it whenever you install either of them.

---

## How it fits together

```mermaid
flowchart TD
    idea["💡 Business idea"] --> planner["ticket-planner<br/>11 planning phases"]
    planner --> epic["Initiative epic +<br/>planned tickets in Linear"]
    epic --> fleet["fleet-controller<br/>dispatch + monitor"]
    fleet --> auto["ticket-auto-pipeline<br/>appraise → implement → verify → merge"]
    auto --> pr["✅ Merged PR"]
    auto -.->|execution feedback| fleet
    fleet -.->|aggregated feedback| planner

    manual["🎫 Existing Linear ticket"] --> auto
```

Each layer is independently usable. The dotted lines are the feedback ring: what actually happened during execution flows back so the planner can re-plan.

**Determinism boundary** — the design rule that runs through every plugin: *bash orchestrates, Claude reasons.* State parsing, phase routing, gate decisions, and every Linear mutation are deterministic bash. Investigation, implementation, and review are Claude agents. No LLM ever decides a state transition.

---

## Getting started

### 1. Install

```bash
# Add this marketplace (one-time)
claude plugin marketplace add willard-pro/claude-plugins

# Install the core pipeline
claude plugin install ticket-auto-pipeline@willard-pro-claude-plugins
```

Add the others as needed:

```bash
claude plugin install ticket-planner@willard-pro-claude-plugins
claude plugin install fleet-controller@willard-pro-claude-plugins
```

### 2. Set credentials

In `~/.claude/settings.local.json`:

```json
{
  "env": {
    "LINEAR_API_KEY": "lin_api_...",
    "GITHUB_PERSONAL_ACCESS_TOKEN": "ghp_...",
    "ANTHROPIC_AUTH_TOKEN": "sk-ant-..."
  }
}
```

| Variable | Purpose | Where to get it |
|----------|---------|-----------------|
| `LINEAR_API_KEY` | Linear ticket reads and mutations | Linear → Settings → API |
| `GITHUB_PERSONAL_ACCESS_TOKEN` (or `GH_TOKEN`) | PR creation and review | GitHub → Settings → Developer settings → Tokens (`repo`, `pull_requests` scopes) |
| `ANTHROPIC_AUTH_TOKEN` | Claude API access | console.anthropic.com |

Full optional-variable reference: [ticket-auto-pipeline README → Required Environment](ticket-auto-pipeline/README.md#required-environment).

### 3. Configure MCP servers

The pipeline needs three MCP servers in `~/.claude.json`:

```json
{
  "mcpServers": {
    "linear-server": {
      "command": "npx",
      "args": ["-y", "@linear/mcp-server"],
      "env": { "LINEAR_API_KEY": "${LINEAR_API_KEY}" }
    },
    "playwright": {
      "command": "npx",
      "args": ["-y", "@anthropic/mcp-server-playwright"]
    },
    "github": {
      "command": "npx",
      "args": ["-y", "@anthropic/github-mcp-server"],
      "env": { "GITHUB_PERSONAL_ACCESS_TOKEN": "${GITHUB_PERSONAL_ACCESS_TOKEN}" }
    }
  }
}
```

`linear-server` handles tickets, `playwright` drives browser verification, `github` manages PRs. **Restart Claude Code after adding these.**

### 4. Point the pipeline at your code

In the `CLAUDE.md` of the directory you'll run Claude Code from:

```markdown
REPOS_ROOT: /home/you/repos
LOCAL_URL: http://localhost:5173
UAT_URL: https://staging.example.com
```

`REPOS_ROOT` is where your source repos live. `UAT_URL` is the deployed environment the verify phase tests against.

Also export `REPOS_ROOT` as an environment variable (for example in the `env` block of `~/.claude/settings.local.json`, next to `LINEAR_API_KEY`). `/ticket-auto` reads it from `CLAUDE.md` and exports it for its own phases, but the local manifest layer (`lib/manifest-read.sh`) reads only the environment, even though `/ticket-env-check` reports `REPOS_ROOT` as OK. The standalone `approve.sh` and `reject.sh` scripts also fall back to `./CLAUDE.md`, so run them from the tickets root.

### 5. Validate before your first run

From inside Claude Code:

```
/ticket-env-check
```

Then confirm your Linear team has the workflow states and labels the state machine expects:

```bash
bash "$(find ~/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline \
  -name validate-linear-config.sh -type f | sort -V | tail -1)"
```

Add `--dry-run` to preview without failing. **Fix every failure before running a pipeline** — a missing Linear state will stop a run mid-flight. See [state machine drift](ticket-auto-pipeline/README.md#state-machine-drift) if it reports problems.

---

## Your first run

### Path A — you already have a Linear ticket

**1. Write the ticket so the pipeline doesn't have to guess.** Copy a [ticket template](ticket-auto-pipeline/templates/) into the Linear description — `bug`, `feature`, `improvement`, or `security`. This matters more than anything else you'll do: vague acceptance criteria are the top cause of false verification passes. See [why it matters](ticket-auto-pipeline/README.md#ticket-templates).

**2. (Recommended) Prescan your repos once.** Builds durable architecture docs the appraise phase reads instead of re-exploring your codebase every run:

```
/ticket-prescan
```

Optional — the pipeline works without it, just slower and less informed.

**3. Run it.**

```
/ticket-auto CRE-47
```

**What happens:** the pipeline moves your ticket `Backlog → Todo`, investigates the codebase, scores complexity, and writes a plan artifact. It then **stops and waits for you** — by default nothing is implemented until you approve it. Answer any Open Questions in the Linear comment, then run `bash ~/.claude/skills/ticket-approve/approve.sh CRE-47` in your own terminal, from the tickets root, and re-run `/ticket-auto CRE-47` to continue. Approval is a fact in the ticket's local manifest, not a Linear label: adding an `approved` label (or dragging the card) in Linear does nothing, because the Linear column and labels are display-only.

| Your decision | Command | Effect |
|---|---|---|
| Approve the plan | `bash ~/.claude/skills/ticket-approve/approve.sh CRE-47` in your own terminal, from the tickets root (`/ticket-approve CRE-47` prints it) | Shows the plan and any Regression Risk and asks you to type one id back (the risk id when a risk is shown, else the ticket id), records your approval in the local manifest and moves the ticket `Approve → Ready`. Re-run `/ticket-auto CRE-47` to implement. Not runnable from inside a Claude Code session: approval is a person's decision. |
| Reject the plan | `bash ~/.claude/skills/ticket-reject/reject.sh CRE-47` in your own terminal (`/ticket-reject CRE-47` prints it) | Clears any approval and moves the ticket `Approve → Todo` for re-appraisal. |
| Drop the ticket | `/ticket-cancel CRE-47 --reason "duplicate of CRE-12"` | Moves the ticket to `Canceled` for good and records why. Tickets blocked by it stay blocked. |

Both commands need `REPOS_ROOT` set as an **environment variable** in the Claude Code session (see step 4 of Getting started) — they read and write the local manifest under `$REPOS_ROOT/.ticket-auto/`.

**4. To reduce gating** once you trust it:

```
/ticket-auto CRE-47 --auto
```

| Mode | Simple ticket | Complex ticket | PR merge |
|------|---------------|----------------|----------|
| `--manual` (default) | ⛔ waits for you | ⛔ waits for you | you merge |
| `--semi-auto` | ✅ proceeds | ⛔ waits for you | simple: auto-merges if clean; complex: you merge |
| `--auto` | ✅ proceeds | ✅ proceeds | auto-merges if clean (Smooth outcome); else you merge |

In `--auto` the pipeline stops for a person only when it has a question it cannot answer: a complex ticket is approved by policy, a Regression Risk is recorded and not gated, and a Smooth complex pull request is merged by the pipeline. `--semi-auto` keeps a person's approval and merge for complex tickets. Read the limits before you choose `--auto`. Full detail: [autonomy modes](ticket-auto-pipeline/README.md#ticket-auto--autonomy-modes).

### Path B — you have an idea, not tickets

```
/ticket-planner plan "Add real-time collaboration to the document editor"
```

The planner runs 11 phases (Appraisal → Discovery → Architecture → Specify → Review → Consensus → Crosscheck → EpicGen → TicketGen → Refinement → Completed) and — once you authorize creation with `resume --create` (below) — produces a Linear epic plus dependency-ordered tickets, each carrying a `Planner Context` block that lets the pipeline skip re-investigation. Refinement runs a deterministic Definition-of-Ready check plus a semantic evaluator pass per ticket before the epic is released to fleet dispatch.

`plan` stops after Crosscheck so you can read the plan before anything is written to Linear. Nothing exists in Linear yet at this point — no epic, no tickets, no manifest. Review the plan, then authorize creation:

```
/ticket-planner resume INIT-42 --create   # EpicGen → TicketGen → Refinement: writes the epic + tickets
```

Only after `resume --create` finishes (Refinement marks the epic dispatch-ready) is there anything to dispatch. Dispatching earlier finds no epic and queues nothing.

Then execute them:

```
/fleet-controller dispatch INIT-42   # queue the planned tickets
```

Queued tickets run only under fleetd with spawning on (`FLEETD_SPAWN_ENABLED=1 bash fleet-controller/bin/fleetd-start.sh --state-dir <workspace>/logs`, see the [fleet-controller README](fleet-controller/README.md#fleetd--the-supervisor-daemon)). `/fleet-controller monitor` detects and intervenes, but it does not start workers.

Details: [ticket-planner README](ticket-planner/README.md) · [fleet-controller README](fleet-controller/README.md).

### Where output lands

| What | Where |
|------|-------|
| Ticket workspace (notes, plans, logs) | `tickets/{TICKET-ID}--{slug}/` in your working directory |
| Pipeline log (the crash-recovery checkpoint) | `tickets/{TICKET-ID}--{slug}/pipeline.log` |
| Prescan architecture docs | `$REPOS_ROOT/.ticket-auto/{repo}/docs/` |
| Planner initiative state | `$REPOS_ROOT/.ticket-auto/initiatives/{INIT-ID}/` |
| Fleet health report | `logs/reports/fleet-dashboard.md` |

### If a run gets interrupted

Just run the same command again — `/ticket-auto CRE-47`. The pipeline log is a checkpoint; the router reads it, finds the last completed step, and resumes there. Nothing is lost on a crash, timeout, or closed session.

---

## What happens during a run

Seven phases, each spawned as an isolated Claude agent with clean context:

```
APPRAISE → EXEC → GATE → IMPLEMENT → VERIFY → PR-REVIEW → MAINTENANCE
```

| Phase | Does what |
|-------|-----------|
| `APPRAISE` | Investigates the codebase, traces call chains, scores complexity |
| `EXEC` | Writes the plan artifact (`simple-fix.md` or an OpenSpec change) |
| `GATE` | **Deterministic bash** — artifact exists? complexity coherent? approved? |
| `IMPLEMENT` | Makes the code changes, commits, pushes |
| `VERIFY` | Drives the real app in a browser via Playwright against your acceptance criteria |
| `PR-REVIEW` | Reviews the diff against the ticket's requirements, iterates on feedback |
| `MAINTENANCE` | Documentation and wiki upkeep |

Meanwhile a Linear state machine tracks the ticket:

```
Backlog → Todo → Approve → Ready → Review → UAT → Done
```

Two rework loops exist: failed PR review and failed verification both send the ticket back to `Ready` for another pass (capped at 3 attempts each). **Safety gates** halt the run on structural failures — missing artifacts, revoked approvals, unparseable verdicts — each emitting a diagnosable code like `EXEC_NO_ARTIFACT`. See the [gate-stop code table](ticket-auto-pipeline/README.md#gate-stop-codes) for what each one means and how to fix it.

Interactive diagrams (open locally in a browser): [ticket-auto pipeline](docs/ticket-auto-pipeline-diagram.html) · [planner pipeline](docs/ticket-planner-pipeline-diagram.html)

---

## Something went wrong

| Symptom | Start here |
|---------|-----------|
| `/ticket-env-check` reports FAIL | [Env check failures](ticket-auto-pipeline/README.md#env-check-failures) |
| "Linear API key not configured" | [MCP auth errors](ticket-auto-pipeline/README.md#mcp-auth-errors) |
| Validator reports missing states/labels | [State machine drift](ticket-auto-pipeline/README.md#state-machine-drift) |
| Pipeline halted with a `GATE_STOP` code | [Gate-stop codes](ticket-auto-pipeline/README.md#gate-stop-codes) |
| Run died partway through | [Resuming an interrupted run](ticket-auto-pipeline/README.md#resuming-an-interrupted-run) — or just re-run it |
| Pipeline seems hung | `/fleet-controller status` |
| Want a post-mortem of a failed run | `/ticket-retro CRE-47` |

---

## Documentation map

**Start with the plugin README that matches your goal:**

| Document | For | Contents |
|----------|-----|----------|
| [ticket-auto-pipeline/README.md](ticket-auto-pipeline/README.md) | Users | Quickstart, all slash commands, autonomy modes, safety gates, templates, troubleshooting |
| [ticket-planner/README.md](ticket-planner/README.md) | Users | Quickstart, planning modes, branch-directive flags, resume |
| [fleet-controller/README.md](fleet-controller/README.md) | Operators | Modes, detection engines, escalation, fleetd daemon, configuration |

**Going deeper:**

| Document | For | Contents |
|----------|-----|----------|
| [ticket-auto-pipeline/plugin-overview.md](ticket-auto-pipeline/plugin-overview.md) | Maintainers | Full architecture and design rationale |
| [ticket-planner/docs/ticket-planner.md](ticket-planner/docs/ticket-planner.md) | Maintainers | State machine, contracts, confidence derivation, re-planning |
| [fleet-controller/docs/fleet-controller.md](fleet-controller/docs/fleet-controller.md) | Operators | Detection engines, intervention safety model, crash recovery |
| [docs/branch-directive-schema.md](ticket-auto-pipeline/docs/branch-directive-schema.md) | Developers | Shared epic-branch directive format |
| [docs/planner-context-schema.md](ticket-auto-pipeline/docs/planner-context-schema.md) | Developers | The planner → pipeline handoff contract |
| [pipeline-log-format.md](ticket-auto-pipeline/pipeline-log-format.md) | Developers | Log schema — the crash-recovery checkpoint |
| [CHANGELOG.md](CHANGELOG.md) | Everyone | What changed between versions |

**Contributing:** each plugin's `CLAUDE.md` is the agent-facing guidance file — architecture, library reference, and known sharp edges. Start at the [root CLAUDE.md](CLAUDE.md).

---

## Upgrading

```bash
rm -rf ~/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline
claude plugin install ticket-auto-pipeline@willard-pro-claude-plugins
```

The SessionStart hook re-syncs the shared scripts on next launch, and removes the ones a version dropped. After an update inside a running session, the next command of any plugin (a ticket run, an operator script, an env check, a fleetd cycle) re-syncs them itself (`TICKET_LIB_SYNC_CHECK=off` disables this). **Upgrade note:** after upgrading to these versions (ticket-auto-pipeline 0.188.0, fleet-controller 0.74.0, ticket-planner 0.92.0, grill-me 0.8.0) start one new session and restart fleetd. Leftovers from before these versions are not removed automatically. Your Linear config, credentials, and ticket workspaces are untouched. Check the [CHANGELOG](CHANGELOG.md) for breaking changes. **Upgrade note (ticket-auto-pipeline 0.189.0, fleet-controller 0.75.0, ticket-planner 0.93.0, grill-me 0.9.0):** point the fleetd service unit or watchdog at `fleet-controller/bin/fleetd-start.sh` once (install a stable copy, for example `sudo install -m 0755 <fleet-controller folder>/bin/fleetd-start.sh /usr/local/bin/`, and remove any `PYTHONPATH` line). It finds the installed version on every start, so later updates need no edit. A watchdog matches the process with `pgrep -f 'fleetd/__main__.py'`, and a script that reads the pidfile takes line 1 only (line 2 is the version).

---

## License

UNLICENSED — proprietary.
