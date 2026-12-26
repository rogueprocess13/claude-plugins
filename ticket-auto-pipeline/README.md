# ticket-auto-pipeline

Fully autonomous Linear ticket pipeline as a Claude Code plugin. Appraise, implement, verify, and merge — zero user input required.

## Install

```bash
# Add the marketplace first (one-time)
claude plugin marketplace add willard-pro/claude-plugins

# Install the plugin
claude plugin install ticket-auto-pipeline@willard-pro-claude-plugins
```

Verify everything is wired up — from within Claude Code:

```
/ticket-env-check
```

This validates all required env vars (`LINEAR_API_KEY`, `GITHUB_PERSONAL_ACCESS_TOKEN`/`GH_TOKEN`, `ANTHROPIC_AUTH_TOKEN`) and CLAUDE.md fields. Fix any failures before running pipeline commands.

## Quickstart

After install, get through these steps before running your first pipeline:

**1. Set environment variables** in `~/.claude/settings.local.json`:

```json
{
  "env": {
    "LINEAR_API_KEY": "lin_api_...",
    "GITHUB_PERSONAL_ACCESS_TOKEN": "ghp_...",
    "ANTHROPIC_AUTH_TOKEN": "sk-ant-..."
  }
}
```

**2. Configure MCP servers** in `~/.claude.json` (see [MCP Config](#required-mcp-servers) below for full examples).

**3. Set project fields** in your working directory's `CLAUDE.md`:

```markdown
# CLAUDE.md
REPOS_ROOT: /home/you/repos
LOCAL_URL: http://localhost:5173
UAT_URL: https://staging.example.com
```

`REPOS_ROOT` must **also** be set as an environment variable (e.g. in the `env` block of `~/.claude/settings.local.json`). `/ticket-auto` reads it from `CLAUDE.md` and exports it for its phases, but the local manifest layer (`lib/manifest-read.sh`) reads only the environment — `/ticket-env-check` does not catch this. The standalone `approve.sh` / `reject.sh` scripts also fall back to `./CLAUDE.md`, so run them from the tickets root.

**4. Validate the full setup** from within Claude Code:

```
/ticket-env-check
```

Then confirm your Linear team's states and labels match the state machine:

```bash
bash "$(find ~/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline \
  -name validate-linear-config.sh -type f | sort -V | tail -1)"
```

(Working from a clone of this repo instead? The script is at `ticket-auto-pipeline/skills/ticket-flow/validate-linear-config.sh`.)

**5. Run your first pipeline:**

```
/ticket-auto <ticket-id>
```

Use `--semi-auto` or `--auto` for reduced gating (see [Autonomy Modes](#ticket-auto--autonomy-modes)). In `--auto` the pipeline also approves complex tickets by itself and merges their pull requests when the outcome is Smooth.

## Ticket Templates

The pipeline extracts structured data from Linear ticket descriptions at multiple phases. Poorly written tickets cause the pipeline to guess — increasing appraise time, triggering false verification passes, and burning extra LLM cycles recovering information that should have been in the ticket.

The [`templates/`](templates/) directory provides four ready-to-copy templates for creating tickets that give the pipeline exactly what it needs:

| Template | Label | Use when |
|----------|-------|----------|
| [`bug.md`](templates/bug.md) | `bug` | Something that worked before is now broken |
| [`feature.md`](templates/feature.md) | `feature` | Net-new capability that doesn't exist yet |
| [`improvement.md`](templates/improvement.md) | `improvement` | Improving or extending an existing feature |
| [`security.md`](templates/security.md) | `security` | Vulnerability, auth bypass, or data exposure |

**Why it matters for the pipeline:**

| Template field | Pipeline phase that reads it | Without it |
|----------------|------------------------------|------------|
| Atomic acceptance criteria | `ticket-verify` — one criterion = one browser assertion | Pipeline expands vague phrases at verify time; risks false passes |
| Test User | `ticket-verify` pre-flight (Step 1.7a) | Falls back through 4 sources; may pick the wrong user |
| Navigation Path (click-by-click) | `ticket-verify` — drives Playwright navigation | Direct URL navigation breaks Angular session state |
| Scope table | `ticket-appraise` — fires multi-service / cross-layer complexity axes | Complexity may be underscored; simple-fix artifact generated for a complex ticket |
| Test Data Prerequisites | `ticket-verify` pre-flight gate | Verify runs against missing data and fails with misleading errors |

Copy the relevant template into the Linear ticket description before running `/ticket-auto`. The pipeline will parse the structure without needing to infer it.

## Required Environment

| Variable | Purpose |
|----------|---------|
| `LINEAR_API_KEY` | Linear API authentication |
| `GITHUB_PERSONAL_ACCESS_TOKEN` (or `GH_TOKEN`) | GitHub CLI + PR operations |
| `ANTHROPIC_AUTH_TOKEN` | Claude API key |

Optional:

| Variable | Purpose |
|----------|---------|
| `ANTHROPIC_BASE_URL` | Custom API endpoint |
| `ANTHROPIC_MODEL` / `ANTHROPIC_DEFAULT_OPUS_MODEL` etc. | Model overrides |
| `GIT_AUTHOR_NAME` / `GIT_AUTHOR_EMAIL` | Commit authorship |
| `UAT_URL` | UAT environment URL for verification |
| `REPOS_ROOT` | Workspace root. Also declared in `CLAUDE.md` (below), but **must be exported in the environment too** for anything that reads the local manifest layer (`lib/manifest-read.sh` reads only the environment — no `CLAUDE.md` fallback, no default). `/ticket-auto` exports it for its own phases. |
| `TICKET_AUTONOMY` | Default autonomy mode — `manual` (default), `auto`, or `semi-auto` |
| `TICKET_RECORD` | `true` records every ticket as if `--record` were passed (only warns when `RECORD_ALLOWED` is unset) |
| `RECORD_DISABLE` | `true` turns recording off for a ticket whose log already has it on |
| `RECORD_ALLOWED` | Also a `CLAUDE.md` field. Environments `--record` may capture: `local` and/or `uat`, comma-separated. **Name only environments holding synthetic data.** `--record` is refused without it |
| `RECORD_UAT_SYNTHETIC` | Also a `CLAUDE.md` field. Must be `true` for `uat` in `RECORD_ALLOWED` to count |
| `RECORD_BOARD_URL` | Also a `CLAUDE.md` field. The Linear project or view URL the board recorder screenshots. See [Recording a Run](#recording-a-run---record) for the setup |
| `FAST_PATH_CONFIDENCE_THRESHOLD` | Also a `CLAUDE.md` field. The planner confidence a planned ticket that is not pre-approved needs to take the appraise fast path. Default `0.85`; allowed `0.60` to `1.00`. See [Fast-path confidence threshold](#fast-path-confidence-threshold) |
| `VERIFY_ALWAYS_RESTART` | Also a `CLAUDE.md` field. One service name (a repository under `REPOS_ROOT`) that ticket-verify adds to every `env-start.sh --restart <services>` call, for example the front end that serves `LOCAL_URL`; it also gets a verify worktree when the ticket has commits there. No default: unset, only the services the ticket names are restarted |
| `PR_REVIEW_FIX_SEVERITY` | Also a `CLAUDE.md` field. The lowest severity of PR review finding that a review round fixes: `blocker`, `major`, `minor` or `nit`. Default `major`. See [PR review: what a round fixes](#pr-review-what-a-round-fixes) |

Fleet controller configuration (all optional, safe defaults):

| Variable | Default | Description |
|----------|---------|-------------|
| `FLEET_POLL_INTERVAL` | 30 | Seconds between monitor mode cycles |
| `FLEET_STALL_WARN_SECS` | 300 | Stale heartbeat threshold for WARN |
| `FLEET_STALL_KILL_SECS` | 900 | Stale heartbeat threshold for KILL |
| `FLEET_STALL_RESTART_SECS` | 1800 | Stale heartbeat threshold for KILL+RESTART |
| `FLEET_ABANDON_WARN_HOURS` | 1 | Abandonment threshold for WARN |
| `FLEET_ABANDON_KILL_HOURS` | 4 | Abandonment threshold for KILL+RESTART |
| `FLEET_MAX_RESTARTS` | 2 | Max automatic restarts before giving up |
| `FLEET_AUTO_RESTART` | false | Must be `true` to enable automatic restarts |
| `FLEET_DRY_RUN` | false | When `true`, interventions are logged not executed |
| `FLEET_MAX_LOG_AGE_HOURS` | (unset) | Skip pipeline logs older than N hours (unset = scan all) |

## Required MCP Servers

The pipeline requires three MCP servers configured in `~/.claude.json` (or `.claude.json` in your project root):

```json
{
  "mcpServers": {
    "linear-server": {
      "command": "npx",
      "args": ["-y", "@linear/mcp-server"],
      "env": {
        "LINEAR_API_KEY": "${LINEAR_API_KEY}"
      }
    },
    "playwright": {
      "command": "npx",
      "args": ["-y", "@playwright/mcp@<pinned version>", "--headless", "--isolated", "--browser", "chromium"]
    },
    "github": {
      "command": "npx",
      "args": ["-y", "@anthropic/github-mcp-server"],
      "env": {
        "GITHUB_PERSONAL_ACCESS_TOKEN": "${GITHUB_PERSONAL_ACCESS_TOKEN}"
      }
    }
  }
}
```

| Server | Purpose |
|--------|---------|
| `linear-server` | Linear ticket operations (issue reads, state/label mutations) |
| `playwright` | Browser automation for UAT verification |
| `github` | PR management, code review, and CI checks |

Restart Claude Code after adding MCP servers.

**Playwright: use the pipeline's pinned definition.** Do not write the `playwright` entry by hand. The pipeline ships `mcp/playwright.json` (an exact `@playwright/mcp` version, `--headless --isolated --browser chromium`), the one place the version is pinned. A server with no `--browser` launches Chrome from `/opt/google/chrome`, and `@playwright/mcp@latest` moves past the browser build you installed: both show "Connected" and still fail every browser call. Set up once per host:

```bash
bash ~/.claude/skills/lib/playwright-setup.sh install      # the browser the pin launches (idempotent)
bash ~/.claude/skills/lib/playwright-setup.sh add-command  # prints the `claude mcp add -s user playwright ...` line
bash ~/.claude/skills/lib/playwright-setup.sh check        # starts the server and a browser: OK or FAIL <reason>
```

fleetd workers run with `--setting-sources project,local` and do **not** load user-scope servers, so fleetd passes the pinned file itself with `--mcp-config` (`FLEET_WORKER_PLAYWRIGHT_MCP`, default on). If the tickets root's `.mcp.json` defines `playwright`, fleetd passes nothing and that definition wins. See [docs/skills/ticket-verify.md](docs/skills/ticket-verify.md#playwright-mcp-setup-browser-mode).

## Slash Commands

### Core Pipeline

| Command | What it does |
|---------|-------------|
| `/ticket-auto <id>` | Full autonomous pipeline. `--record` also keeps pictures of the run — see [Recording a Run](#recording-a-run---record) |
| `/ticket-appraise <id>` | Investigation + complexity analysis |
| `/ticket-appraise-exec <id>` | Artifact creation (simple-fix.md or openspec change) |
| `/ticket-implement <id>` | Implementation workflow |
| `/ticket-verify <id>` | Post-implementation Playwright UAT |
| `/ticket-pr-review <id>` | PR code review pass |
| `/ticket-pr-iterate <id>` | Iteration on PR feedback |
| `/ticket-prescan [path]` | Build durable agent-knowledge docs for a repo |
| `/ticket-qa <id>` | Trial: one independent QA run on a bug ticket that passed VERIFY; you label the findings. `/ticket-qa report` sums them up |
| `/ticket-record-stitch <id>... [--out FILE]` | Build a video from the recordings of tickets that ran with `--record` (needs `ffmpeg`). `--clip <id>` builds one ticket's verification clip. `--epic <epic-id>` builds one video from all child tickets of an epic. `--anim` adds a pixel-art coder; `--no-overlay` drops the token/time/agent text. |

### Human Decisions

Approval and rejection are facts in the ticket's local manifest (tracker-approval-by-script). Adding or removing an `approved` label in Linear, or moving the card, has no effect — the Linear column and labels are a display-only projection.

| Command | What it does |
|---------|-------------|
| `bash ~/.claude/skills/ticket-approve/approve.sh <id>` | Approve a ticket held at the gate. Run it yourself in an interactive terminal, from the tickets root: it shows the ticket, its stage, the `## Blast Radius` targets and Verification Plan rows notes.md holds (for reading; at most 12 rows each), the plan you are approving (a 12-hex plan id and its files) and, last, every version of the ticket's Regression Risk that no person has acknowledged, in full. It asks one question. With a risk on screen you type the 12-character id of the last risk version shown; with none you type the ticket id. That one answer fires `human-approve` (`Approve → Ready`), records `approved: true` / `approval_provenance: human` in the manifest, binds the approval to that plan (`approved_plan`), clears a `needs-info` flag and, when a risk was shown, records one acknowledgement for each version shown and for no other (the same `regression_acks` entry and `gate-released` event `regression-ack.sh` writes, with `via: "approve"` in the event), so implementation does not stop a second time. Nothing is written before the answer; a plan, a risk section or a list of versions that changed while on screen records nothing (exit 6). It never acknowledges a risk it could not show: when the risk cannot be read or is not plain text it says so, asks for the ticket id and approves the plan only. For a ticket already approved for its plan it shows and acknowledges no risk. Output adds `regression_risk=none\|acknowledged\|outstanding\|withheld`, `regression_risk_versions=<n>` and, when an acknowledgement was attempted, `regression_ack_event=written\|failed`; for `outstanding` and `withheld` it names the `regression-ack.sh` command below. Exit 20: the plan is approved but the acknowledgement was not recorded; run `regression-ack.sh`. Limit: a ticket that is never held at the entry gate (a simple ticket in semi-auto mode), and a risk that changes after a still-valid approval, still use `regression-ack.sh`. In `auto` mode a Regression Risk does not block the ticket, so no acknowledgement is needed; for `outstanding` and `withheld` the closing line then says the risk is recorded, and a person who types the risk id still records a real acknowledgement. If the plan is later changed other than by appending to it, the ticket holds with `PLAN_CHANGED_SINCE_APPROVAL` until you run it again. With no plan artifact it refuses (exit 7). Re-run `/ticket-auto <id>` afterwards. It refuses (exit 4) inside a Claude Code session or a fleetd worker and when there is no terminal, and no flag skips that; `flow.sh` and the manifest writer refuse a `human` approval the same way. `/ticket-approve <id>` in a session only prints this command. The Linear card moves at once only when that shell has `LINEAR_API_KEY` (exported, or in a `.env` at or above the tickets root); without it the manifest fact is still recorded and the card follows on the next outbox drain (the next `/ticket-auto` run or fleetd's pusher pass). Limit: a process that allocates its own pseudo-terminal, or writes the manifest file directly, is not stopped. |
| `bash ~/.claude/skills/ticket-reject/reject.sh <id>` | Reject the plan, from your own terminal like the approval above (same refusals, the ticket id typed back): fires `human-reject` (`Approve → Todo`) and clears the approval fact, so the ticket is re-appraised. `/ticket-reject <id>` in a session only prints this command. |
| `/ticket-cancel <id> --reason "<why>"` | Retire a ticket nobody will finish: fires `cancel` (any state except Done → `Canceled`), clears the four projected labels and the approval, and writes `META\|cancel` and `META\|outcome\|info\|cancelled: …` to the pipeline log. Canceled is final. Tickets blocked by it are **not** released; the command lists them. Refused while a worker for the ticket is alive (`--force` overrides). Do not set Canceled by hand in Linear. |
| Answer Open Questions | Reply in the ticket's Linear comment thread before approving; the gate-reconcile agent folds the answers into the plan on the next run. |
| An `[agent-assumed]` question | A judgment call the agent answered from the ticket's own text: its decision, a quote of at least 5 words from a named section of the ticket (never a comment) and whether an acceptance criterion changes. `lib/assumed-question.sh` checks each one, and the appraisal comment lists the valid ones under "Assumptions made". In `auto` mode a valid one does not hold the ticket: the entry gate records it, the pull request body lists it under "Assumptions (not approved by a person)", and verify and PR review check a changed criterion's new wording. When an assumption changed an acceptance criterion, the pull request waits for your merge. In every other mode, and when the check demotes it, it holds the ticket like a `[needs-human]` one: answer it the same way. `ASSUMED_QUESTIONS_MAX` in the tickets root `CLAUDE.md` (default 3, `0` turns the tag off) is read from that file only. |
| Read the hold message | A hold that waits for an approval is announced in the tracker comment, in Slack and by `/ticket-auto`. Each says why the ticket is held, for a complex ticket which complexity axes fired (`Complex because of: multi-service (2), blast-radius (3).`), whether approving also acknowledges a recorded Regression Risk (never said in `auto` mode, where a risk is not gated), and names one command, `approve.sh`. A hold for an open question says `The plan has a question that only a person can answer, so the ticket waits for a person's approval.` Only axis names from a fixed list, whole-number weights and fixed sentences are sent to the tracker and Slack; nothing is copied from notes.md or the log. |
| `bash ~/.claude/skills/lib/adversarial-override.sh [--log-file F] <id> --reason "<why>"` | Accept a plan the adversarial review BLOCKED without another review round. Writes `META\|adversarial-override\|info\|reason=…`, an `EXEC\|adversarial-review\|done\|WARNINGS — HUMAN OVERRIDE: …` line (so resume continues) and a WARN `adversarial_review` verifier-result (so `flow.sh`'s verdict gate does not refuse `pr-review-pass-*` later). Run it from a plain terminal: it refuses when `CLAUDE_CODE_SESSION_ID`, `FLEET_WORKER_PID` or `FLEET_GENERATION` is set (exit 4), needs a non-empty reason (exit 2), and refuses when no adversarial BLOCK is live (exit 5). The log defaults to `$FLEET_PIPELINE_LOG_DIR` (else `./logs`)`/<id>-pipeline.log`. A hand-written `done\|WARNINGS` line no longer clears the verdict gate ([#610](https://github.com/willard-pro/claude-plugins/issues/610)). Re-run `/ticket-auto <id>` afterwards. |
| `bash ~/.claude/skills/lib/regression-ack.sh <id> [--note "<why>"]` | Acknowledge a ticket's Regression Risk (the `## ⚠️ Regression Risk` section of notes.md, written when the plan touches code a prior fix touched) when `approve.sh` did not: the ticket was never held at the entry gate, the risk appeared or changed after the approval, or `approve.sh` reported `outstanding`, `withheld` or exit 20. The pipeline records every version of that section it sees in the ticket manifest, and in `semi-auto` and `manual` mode implementation holds until a person has acknowledged every recorded version. In `auto` mode the risk is recorded and not gated, so this script is not needed for the ticket to go on. The script prints each unacknowledged version with a risk id (also versions notes.md no longer shows, from the recorded text) and asks you to type the last id back; only then does it record the version it read and append `regression_acks` entries (`risk`, `provenance: human`, `by`, `at`, `note`) and write `gate-released` outbox events. A run you abort records nothing, not even the risk version (before 0.182.0 it recorded the version first). So a changed section holds again, a deleted or renamed section still holds, and putting an old acknowledged text back does not clear a newer version. Run it from the tickets root, in an interactive terminal, with `REPOS_ROOT` exported. It refuses (exit 4) when `CLAUDE_CODE_SESSION_ID`, `FLEET_WORKER_PID` or `FLEET_GENERATION` is set, and when there is no terminal to ask on (the answer is read from `/dev/tty`, never stdin), so a pipeline agent or a Claude Code Bash call cannot run it. What you read is what you acknowledge: the current version is shown from notes.md itself, an earlier one from the text recorded with it, and each text must hash to the risk id it is shown under or the script refuses (exit 7). It also refuses (exit 7) when the section is not plain text (control or invisible characters, or bytes that are not UTF-8), since such text can hide or rewrite what your terminal shows: have the section rewritten as plain text. An earlier version recorded in that state has no stored text; the script says so and prints none of it, so you acknowledge that version unread, knowingly. Limits: this is not a sandbox. An agent that allocates its own pseudo-terminal, or writes the manifest file directly, gets past it, and asking an agent to do so hands it your decision. Editing notes.md acknowledges nothing ([#771](https://github.com/willard-pro/claude-plugins/issues/771)). Re-run `/ticket-auto <id>` afterwards. |

The two slash commands need `REPOS_ROOT` in the environment (see [Required Environment](#required-environment)).

**What is recorded about a decision.** All of it stays in local files. The approver's name is never sent to the tracker.

- An approval writes `approved_plan.by` and `recorded_at` to the ticket manifest, and a `last_approval` field (`provenance`, `at`, and for a person `by` and the 12-hex plan id) that stays after the approval is cleared at the end of implementation. `by` is `TICKET_APPROVE_BY`, else `git config user.name`, else `$USER`.
- The `human-approved` outbox event carries `provenance` (`human` or `policy`). Every entry-gate pass on a person's approval writes one `gate-released` event, so each `gate-held` has a release with a time. An acknowledgement recorded by `approve.sh` writes `gate-released` with `gate: "regression-risk"` and `via: "approve"`.
- The pipeline log gets `META|complexity-axes` (which axes made the ticket complex, and the source of the class) and, from gate reconcile, `amended #N` and `clean — answers recorded`.
- `runs.jsonl`: the `human` record takes the approval from the manifest and needs no tracker key; the `merge` record has `merged_by`.

**Human cost report.** From the tickets root:

```bash
bash ~/.claude/skills/lib/human-cost-report.sh          # markdown
bash ~/.claude/skills/lib/human-cost-report.sh --json   # one JSON object
```

It reads the outboxes, pipeline logs, manifests and `runs.jsonl`, and prints the wait from hold to release per gate kind, the holds where the person changed something (a rejection, an amendment, recorded answers, a re-hold), the human actions per ticket, and complexity class against outcome by the source of the class. It uses no model and no network, and writes nothing. Waits are wall-clock time, nights and weekends included. An approval that also acknowledged the risk counts as one action; the stop it saved shows as a missing `regression-risk` hold row, not as a number. The report ends with a list of what it cannot see. Exit 0 report (also when there are no tickets), 2 usage, 3 log directory not found, 4 no `jq`.

**After you merge a pull request yourself.** A run can end with its pull request left for a person to merge (a complex ticket outside the `auto` rule, a Rough or Hard outcome, a manual Merge Policy). The ticket then waits in `UAT` (a ticket with a UAT step) or in `Review` (an epic child), and `flow.sh` refuses `uat-pass` with exit 11 until the merge is on record in `logs/runs.jsonl`. With fleetd running, its merge poll records the merge by itself. With this plugin alone, do one of these after you merged:

```bash
# from the tickets root, in your own terminal (refused in an agent session); REPOS_ROOT must be set
bash ~/.claude/skills/lib/merge-poll.sh --observe <TICKET-ID> <OWNER/REPO> <PR-NUMBER> logs/runs.jsonl
```

It reads the pull request from GitHub, records the merge, prints `OBSERVED=`, `MERGE_STATE=` and `STAGE=`, and moves a ticket that waits in `Review` to `Done` (exit 0). A ticket in `UAT` stays there: run its UAT step, which `uat-pass` now accepts. Or run `/ticket-auto <TICKET-ID>` again: at its end the run reads the pull requests the ticket's log names and records a merge it finds (`lib/merge-poll.sh --later-run`, called by `pipeline-finalize.sh`). Before pipeline 0.231.3 a second run did not do this.

### Flow Control

| Command | What it does |
|---------|-------------|
| `/ticket-flow <id> <trigger>` | State/label mutation executor (wraps `flow.sh`) |
| `/ticket-setup <id>` | Ticket workspace scaffolding |
| `/ticket-retro [id]` | Pipeline failure analysis |
| `/ticket-create` | Log one new ticket through the standard path — template body, readiness check, duplicate check, `_adhoc` manifest. A `PreToolUse` guard denies direct Linear creates and points here (`TICKET_CREATE_GUARD=off` in the Claude Code session environment to bypass — a prefix inside the command has no effect). |

### Monitoring & Fleet Control

| Command | What it does |
|---------|-------------|
| `/ticket-overseer` | Pipeline queue dashboard report (human-facing) |

Fleet monitoring now lives in the separate [`fleet-controller`](../fleet-controller/README.md) plugin — `/fleet-controller status`, `monitor`, `intervene`, `dispatch`, `feedback`. The old `/ticket-fleet-controller` command has been removed.

### Supporting

`ticket-audit`, `ticket-audit-exec`, `ticket-batch-appraise`, `ticket-batch-verify`, `ticket-critique`, `ticket-detect-resume`, `ticket-reproduce`, `wiki-maintenance`, `wiki-note`, `nav-hints`, `app-knowledge`.

## Recording a Run (`--record`)

`/ticket-auto <id> --record` keeps pictures of one ticket's run, and `/ticket-record-stitch` turns them into a short video: the card moving on the board, the feature working in the app, the card reaching Done. Recording is off unless you turn it on, and it is extra output only: it never changes a verdict, a gate decision or a route.

### What is recorded

| Recorded | Not recorded |
|---|---|
| **App frames**: in browser-mode VERIFY, one 1280×800 screenshot per settled step (first page, the page after login, each navigation, each Verification Plan step, each criterion's assertion point) | Any page with a typed password in a form (the login form, a change-password form). The video jumps from the page before login to the page after it |
| **Board frames**: one screenshot of the card's column each time the card moves, taken by the `recorder` board driver once the card is seen in its new column | Build-only and live-backend VERIFY (there is no browser), and REPRODUCE |
| | APPRAISE, IMPLEMENT and PR-REVIEW |
| | Any page whose origin is not `LOCAL_URL` or `UAT_URL`, or whose environment `RECORD_ALLOWED` does not allow |

Frames are screenshots shown for a fixed time (app 1.5 s, board 2 s), not live video.

### Synthetic data only

A recording is made to be shown to other people. **Record only environments that hold synthetic data.**

- `RECORD_ALLOWED` names the environments that may be recorded: `local`, `uat`, or `local,uat`. Any other name makes the field invalid.
- `uat` counts only when `RECORD_UAT_SYNTHETIC=true` is also set. That second field is your statement that UAT holds no real data.
- An explicit `--record` is refused (exit 1, nothing written) when `RECORD_ALLOWED` is unset, invalid or allows nothing. `RECORD_ALLOWED=uat` without `RECORD_UAT_SYNTHETIC=true` allows nothing, so it refuses `--record`.
- `TICKET_RECORD=true` (a fleet- or project-wide default) only warns in that case and records nothing, so it can never stall fleetd.

The rule is enforced in bash, not by the agent: `record.sh` checks the page URL of every screenshot against `LOCAL_URL` / `UAT_URL` and deletes a screenshot it may not keep, and the stitch checks every frame again against the `RECORD_ALLOWED` in force when you stitch.

### Setup (once per tickets root)

App frames need only step 3. Board frames need all of it.

1. **Create a dedicated Linear user** with read-only (or guest) access to the one demo project. Step 4 saves a browser session, and that session is a full login for whoever logged in. Never use your own account.

2. **Install Playwright under the tickets root.** It is not bundled with the plugin; it needs Node.

   ```bash
   mkdir -p "$REPOS_ROOT/.ticket-auto/record" && cd "$REPOS_ROOT/.ticket-auto/record"
   npm init -y                        # keeps npm in this directory; without a package.json it may install into a parent
   npm i playwright
   npx playwright install chromium    # the browser itself goes to ~/.cache/ms-playwright (per user)
   ```

3. **Add the fields to the project `CLAUDE.md`** (the one at `$REPOS_ROOT/CLAUDE.md`):

   ```
   RECORD_ALLOWED = local
   RECORD_BOARD_URL = https://linear.app/<workspace>/project/<project-slug>/...
   ```

   `RECORD_BOARD_URL` must start with `https://linear.app/` and have `/project/` or `/view/` in its path; anything else is refused and no browser is started for it. Open it as a **board** layout, grouped by status, filtered to the demo project, with the pipeline's columns visible (not hidden or collapsed): `Todo`, `Approve`, `Ready`, `Review`, `UAT`, `Done`, and `Canceled` if a cancel is to be shown.

4. **Save the Linear session**, from the tickets root. The driver is not synced to `~/.claude/skills/lib/`, so find it in the installed plugin:

   ```bash
   source ~/.claude/skills/lib/plugin-cache.sh
   RECORDER="$(tap_cache_find ticket-auto-pipeline lib/board-drivers/recorder.sh)"
   bash "$RECORDER" login
   ```

   A browser window opens on `RECORD_BOARD_URL`. Log in as the dedicated user, wait for the board, then press Enter in the terminal. The session is saved to `$REPOS_ROOT/.ticket-auto/record/linear-session.json` (mode 0600, directory 0700, with a `.gitignore` of `*` beside it). The three commands read `REPOS_ROOT` from the environment, else from `./CLAUDE.md`.

   On a host with no display, log in on a machine that has one and pipe the file over:

   ```bash
   ssh <host> 'cd <tickets root> && bash <path to recorder.sh> import' < linear-session.json
   ```

   `bash "$RECORDER" check` prints one word: `ok`, `browser-missing`, `no-session`, `expired`, `timeout` or `error`. In a two-user deployment it prints `two-users`: the browser code is in a folder a worker can write, so the recorder starts nothing there and keeps no board frames.

5. **Set `FLEET_BOARD_DRIVERS=linear,recorder`**, in that order, in the Claude Code session environment (the `env` block of `settings.local.json`) **and** in fleetd's environment. The recorder waits for `linear` to have moved the card; listed first, or not listed, it captures no board frames. fleetd's environment also needs `REPOS_ROOT`, which the driver reads from the environment only.

6. **Run `/ticket-env-check`.** When `RECORD_ALLOWED` is set it adds eight rows, each `ok` or `warn` (a recording problem is never counted as an environment failure). It starts a headless browser once, so it can take up to 30 s.

   | Row | `ok` means |
   |---|---|
   | `RECORD_ALLOWED` | the field is valid and allows at least one environment |
   | `RECORD_BOARD_DRIVERS` | `recorder` is listed after `linear` |
   | `RECORD_BOARD_URL` | the URL has the required shape (the URL itself is not printed) |
   | `RECORD_FFMPEG` | `ffmpeg` is on `PATH` |
   | `RECORD_BROWSER` | Node, Playwright and Chromium start |
   | `RECORD_SESSION` | the saved session still gets past Linear's login page |
   | `RECORD_SESSION_MODE` | the session file is 0600 and its directory 0700 |
   | `RECORD_SESSION_IGNORED` | git would not track the session file |

### Record and stitch

```
/ticket-auto <id> --record
/ticket-record-stitch <id>
```

Recording is noted once in the ticket's pipeline log, so a resume without `--record` keeps recording. Run the stitch from the tickets root at any time; it reads only what is on disk and can be re-run.

| Command | Output |
|---|---|
| `/ticket-record-stitch <id>... [--out FILE] [--order given]` | `./recording-<id>.mp4` (`./recording-<id>-plus<N>.mp4` for several tickets): per ticket a title card, then its board and app frames in time order. Only the latest VERIFY attempt is shown. Tickets come in the order of their first frame; `--order given` keeps the order typed |
| `/ticket-record-stitch --clip <id>` | `<ticket dir>/artifacts/recordings/<id>-verify.mp4`: the latest VERIFY attempt's app frames only |
| `/ticket-record-stitch --epic <epic-id> [--out FILE] [--order given]` | `./recording-<epic-id>-epic.mp4`: the same video for all child tickets of the epic, read from the epic's local manifest. A child with no recordings is left out with a note. An epic with no child ticket, or with no usable frame, writes nothing (exit 3). `--order given` is the manifest's sorted order, not a dependency order |

The epic video shows each ticket as it was verified on its own branch. It is not a recording of the integrated epic, and a ticket that ran without `--record` adds nothing. When fleet-controller runs, it sends one Slack message with this command when every ticket of an epic is Done and at least one has recordings (`FLEET_EPIC_WALKTHROUGH_NOTIFY`, default `true`).

Both take `--no-overlay` and `--anim`:

- **Overlay** (on unless `--no-overlay`): the top right of every frame shows `tokens <total>  out <output>`, the wall-clock time since the ticket started (`HH:MM:SS`, gate holds included) and `agents <n>`. All three come from the ticket's pipeline log, read only, as known at that frame's time, so they step rather than move smoothly. The token counter shows **phase agents' tokens as logged** (`META|tokens` lines), not the cost of the run: the router's own session, bash-only steps and the planner are not in it. `agents` counts the phase agents running at that moment in every ticket of the video, so tickets that ran in parallel show it. A ticket with no pipeline log gets no overlay; an `ffmpeg` without `drawtext` writes the video without text and says so once.
- **`--anim`**: a small, original pixel-art coder loops in the bottom-left corner. It breathes and blinks when no agent is running, types at normal speed with one, and fast with two or more or when output tokens arrive at `RECORD_ANIM_FAST_TPS` per second or more. Each frame is rendered as its own short segment, so this is slower.

The stitch needs `ffmpeg` (with `libx264`). So does `make test` in this repository: the render tests fail, not skip, without `ffmpeg` and `ffprobe`.

### Settings

| Variable | Default | Purpose |
|---|---|---|
| `RECORD_SHOT_TIMEOUT` | 25 | Seconds before a board screenshot is killed. 1–55; any other value means 25. The screenshot script stops itself after 20 s, so this is a backstop |
| `RECORD_SHOT_DEBUG` | (unset) | `1` prints the browser's error text when you run `recorder.sh login` or `check` by hand. Never the session |
| `RECORD_DISABLE` | (unset) | `true` turns recording off for a ticket whose log has it on |
| `RECORD_STITCH_TIMEOUT` | 300 | Seconds one stitch render may take |
| `RECORD_ANIM_FAST_TPS` | 10 | Output tokens per wall-clock second at which `--anim` types fast. A non-negative integer; anything else means 10, with a note |

### When a board frame is missing

Every board frame that was not saved has a line in `<ticket dir>/artifacts/recordings/manifest.jsonl` with a `reason`. The run itself is not affected.

| `reason` | Meaning | Fix |
|---|---|---|
| `superseded` | A later move of the same card was already waiting; only the last one is shot | None needed |
| `board-not-applied` | `linear` had not projected the move yet | Check the driver order and the `linear` driver |
| `column-mismatch` | The card was not seen in the expected column within 20 s | Check the board layout (step 3) |
| `timeout` | The screenshot passed its time limit: the script's own 20 s, or a lower `RECORD_SHOT_TIMEOUT` | Usually a slow browser start or page load. A `RECORD_SHOT_TIMEOUT` above the default does not help |
| `session-expired` | The saved session landed on a login page | `recorder.sh login` |
| `no-session` | There is no saved session | `recorder.sh login` |
| `browser-missing` | Node, Playwright or Chromium is not installed | Step 2 |
| `no-board-url` | `RECORD_BOARD_URL` is not set | Step 3 |
| `bad-board-url` | `RECORD_BOARD_URL` does not have the required shape | Step 3 |
| `shot-failed` | Any other failure | Run `recorder.sh check` with `RECORD_SHOT_DEBUG=1` |

A missing frame is final: the driver does not retry it. No board frames and no board lines in the manifest either usually means the recorder never ran, or ran without finding the ticket's workspace: check `FLEET_BOARD_DRIVERS` and `REPOS_ROOT` in the environment of whatever drained the outbox.

App frames have their own reasons in the same file, such as `env-not-recordable` (the page was not on an allowed environment).

### Known limitation: the board reading is untested against a live Linear board

The code that finds the card on the Linear board page, and the code that recognises Linear's login page, have not been run against a real Linear page; the automated tests use a stand-in browser. If Linear's page differs from what that code expects, every card move gives `column-mismatch` (or a wrong `session-expired`): no board frames, and nothing else goes wrong. App frames and the stitch do not depend on it.

### Retention

Recordings live in the ticket's workspace under `artifacts/recordings/` (frames, `manifest.jsonl`, the clip) and go when the workspace is removed. Nothing else deletes them, and nothing uploads them. A video written by `/ticket-record-stitch` is an ordinary file in the directory you ran it from. The saved Linear session stays in `$REPOS_ROOT/.ticket-auto/record/` until you delete it; delete it when you stop recording.

### If the run stops at "reference-missing"

Under `--record`, VERIFY reads its recording instructions from `references/record.md`. If that file is missing the phase stops (`META|reference-missing|fail`). This only happens on a broken install, never because of a recording problem: reinstall the plugin (see [Upgrading](#upgrading)).

## Architecture

### Layering

All tickets flow through a state machine with nine states. Skills never mutate Linear state or labels directly — every transition is a trigger executed by `/ticket-flow` which wraps `flow.sh`, a deterministic bash script.

```mermaid
stateDiagram-v2
    [*] --> Backlog : ticket created
    Backlog --> Todo : appraise-start
    Todo --> Todo : appraise-start
    Todo --> Approve : appraise-complete
    Approve --> Ready : human-approve
    Approve --> Todo : human-reject
    Ready --> Review : implement-complete
    Review --> Done : pr-review-pass-done
    Review --> UAT : pr-review-pass-uat
    Review --> Done : merge-observed
    Review --> Ready : pr-iterate
    UAT --> Done : uat-pass
    UAT --> Ready : uat-fail
    Backlog --> Review : epic-integration-open
    Review --> UAT : epic-uat-start
    UAT --> Done : epic-uat-pass
    AnyState --> Canceled : cancel
    AnyState : any state except Done
    Done --> [*]
    Canceled --> [*]
```

The two rework loops are `pr-iterate` (code review found gaps) and `uat-fail` (acceptance testing failed). Both send the ticket back to Ready for another implementation pass. **Blocked** is orthogonal — tickets enter it when waiting on external dependencies. **Canceled** is final: `/ticket-cancel` retires a ticket from any state except Done, and no later trigger applies to it.

### Determinism Boundary

```
AI (named agent types)       Deterministic (flow.sh + lib/*.sh)
├─ ticket-appraise-agent      ├─ linear-api.sh (GraphQL client)
├─ ticket-implement-agent     ├─ flow.sh (state machine executor)
├─ ticket-verify-agent        ├─ gate-check.sh (bash gate logic)
├─ ticket-pr-review-agent     ├─ outcome-label-check.sh (outcome guard)
├─ ticket-maintenance-agent   ├─ detect-resume.sh (state parser)
├─ ticket-gate-reconcile-agent├─ validate-linear-config.sh
└─ ticket-auto (thin router)  └─ notes-parse.sh
```

Skills plan, reason, and navigate code. `flow.sh` is a local state machine and does no tracker I/O: it checks the trigger against the ticket's local manifest, writes the new stage and flags there, and emits one event to the ticket's outbox. A board driver (`lib/board-drivers/linear.sh`) drains the outbox later and projects the column and labels to Linear, best-effort. A failed projection is logged (`META|board-projection|fail`, or `META|board-dead-letter` after repeated transient failures); it never changes the pipeline's own state. Exit 7 (`STATE_ASSERTION_FAILED`) is retired.

### Shared Libraries (`lib/`)

| File | Purpose |
|------|---------|
| `linear-api.sh` | GraphQL API with retry logic (3 attempts, backoff). `get_issue`, `get_comments`, `get_team`, `update_issue`, `get_me`, `save_comment`. `resolve_uat_url` resolves the UAT target from env → CLAUDE.md (`get_project_config` no longer exists; it was removed and its last caller deleted). |
| `ticket-dir.sh` | `resolve_ticket_dir <ID>` finds workspace directories matching `{ID}--slug` pattern. |
| `validate-env.sh` | Validates env vars and CLAUDE.md fields required for the pipeline. |
| `notes-parse.sh` | Extracts complexity score from `notes.md`. |
| `config.sh` | Central config with `${VAR:-default}` pattern. Pipeline thresholds, fleet controller settings (`FLEET_STALL_WARN_SECS`, `FLEET_AUTO_RESTART`, etc.), temp file conventions. |
| `spawn-helper.sh` | Agent spawn infrastructure. `spawn_write_env`, `spawn_agent_pre` (pinger/watchdog start + stop-file guard), `spawn_agent_post` (PID reaping + result logging). |
| `heartbeat.sh` | Fine-grained operational log library. 7 helpers (`hb_init`, `hb_decision`, `hb_fallback`, `hb_heartbeat`, `hb_api`, `hb_gate`, `hb_retry`, `hb_source`) validate and write 6-field entries. All helpers are no-ops when `HB_LOG_FILE` is unset. |
| `fleet-detect.sh` | 6 detection engines (phase failures, stalls, zombies, loops, abandonment, flow failures). Aggregator `fleet_detect_all` outputs JSON. |
| `fleet-intervene.sh` | Intervention executor: `fleet_kill_pipeline`, `fleet_restart_pipeline`, `fleet_can_restart`. flow.sh mutex-aware, `FLEET_DRY_RUN` guard. |
| `fleet-dashboard.sh` | Dashboard renderer: `fleet_render_dashboard` (terminal) and `fleet_write_report` (markdown). |
| `gate-check.sh` | Deterministic bash gate logic. `--mode entry` checks artifact, complexity, autonomy. `--mode reapprove` reads the local manifest (no tracker fetch) and applies the entry gate's approval rule: a ticket that needs a person (complex, manual mode or an open `[needs-human]` question) holds on `pr-iterate`'s `policy` approval until a person runs `approve.sh`. `--mode implement` is ticket-implement Step 1's read-only approval guard: the entry gate's provenance rule, so a `policy` approval never starts a complex or manual-mode ticket. `--mode planned` runs the planned-ticket body/readiness checks before APPRAISE (fail fast). Replaces inline LLM reasoning. |
| `outcome-label-check.sh` | Bash-only post-implement guard for Smooth/Rough/Hard outcome label. |
| `detect-resume.sh` | Pipeline log state parser. Called directly as bash by the thin router — outputs 21 routing variables including counters (VERIFY_ATTEMPTS, VERIFY_LAST, ITERATION, RECONCILE_CYCLE, PR_FEEDBACK_CYCLE). |

### Pipeline Log Format

Pipe-delimited: `ISO|PHASE|STEP|STATUS|MSG`. Used by the orchestrator and all sub-agents for progress tracking and crash recovery.

| Status | Meaning |
|--------|---------|
| `start` | Step began |
| `done` | Step completed successfully |
| `fail` | Step failed |
| `skip` | Step skipped |
| `waiting` | Agent spawned, waiting for result |

Phases: `APPRAISE` → `EXEC` → `GATE` → `IMPLEMENT` → `VERIFY` → `PR-REVIEW` → `MAINTENANCE`. `META` is a pseudo-phase for schema version, gate results, outcomes, and artifact paths.

### Heartbeat Log Format

Pipe-delimited: `ISO|CATEGORY|EVENT|STATUS|MSG|DETAIL`. Records decisions, fallbacks, retries, liveness signals, API timing, gate evaluations, and configuration provenance. Complements the pipeline log — pipeline tracks _what_, heartbeat tracks _why_.

| Category | Meaning | Typical status |
|----------|---------|----------------|
| `decision` | Complexity scoring, merge verdicts, autonomy resolution | `fired` |
| `fallback` | Primary path unavailable, fallback activated | `fired` |
| `heartbeat` | Periodic liveness signal during long operations | `ok` |
| `api` | External API call (Linear, GitHub, Playwright) | `ok`, `fail` |
| `gate` | Gate evaluation, trigger dispatch, idempotency checks | `ok`, `fail` |
| `retry` | Error classification and retry decision | `info`, `fired` |
| `source` | Configuration value provenance (UAT_URL resolution, etc.) | `info` |

`DETAIL` is a flat JSON object with string values (`{"key":"value"}`) or `{}`. Schema version **1** — declared as first line: `ISO|META|schema|info|1|{}`. All writes via `lib/heartbeat.sh` helpers; agents supply values, the library enforces format. Consumers: `dashboard.py` (dual-panel view), `report.py` (stall detection), `retro.sh` (trend aggregation), `fleet-detect.sh` (flow failure detection, loop detection).

### Crash Recovery

The thin router calls `detect-resume.sh` directly as bash (no Claude agent spawn) to read the pipeline log and find the last completed step. The router resumes from that point — the log is the checkpoint. After every phase dispatch, the router re-reads state from the log via `detect-resume.sh`. Schema versioning (currently v1) protects against log format drift. Heartbeat log entries provide additional operational context for diagnosing failures during recovery.

## Ticket Auto — Autonomy Modes

`/ticket-auto` accepts an autonomy flag controlling how much human intervention is needed. Resolved in order: CLI arg → `$TICKET_AUTONOMY` env var → `manual` default.

| Flag | Simple ticket at gate | Complex ticket at gate | PR merge |
|------|-----------------------|------------------------|----------|
| `--manual` / no flag | ⛔ HELD | ⛔ HELD | Human approves PR |
| `--semi-auto` | ✅ Auto-approved | ⛔ HELD until a person runs `approve.sh` | Simple: merged after a passing review, whatever the outcome. Complex: a person merges |
| `--auto` | ✅ Auto-approved | ✅ Auto-approved (policy) | Simple: merged after a passing review, whatever the outcome. Complex: merged if outcome = Smooth; with Rough, Hard or no outcome a person merges |

**The contract of `auto` mode (0.185.0).** In `auto` mode the pipeline stops for a person only when it has a question it cannot answer. It no longer stops a ticket because the ticket is complex. `semi-auto` is the earlier behaviour of both modes: complex tickets wait for a person, a Regression Risk needs an acknowledgement, and a person merges a complex ticket's pull request. `manual` holds every ticket, as before.

| | `manual` | `semi-auto` | `auto` |
|---|---|---|---|
| Simple ticket at the gate | waits for a person | approved by policy | approved by policy |
| Complex ticket at the gate | waits for a person | waits for a person | approved by policy |
| Open `[needs-human]` question in the plan | waits for a person | waits for a person | waits for a person |
| Regression Risk | a person acknowledges it | a person acknowledges it | recorded, not gated |
| Pull request of a complex ticket | a person merges | a person merges | the pipeline merges it when the outcome is Smooth; else a person merges |

- **A ticket's mode is the strictest one its log records.** `lib/autonomy.sh` reads every `META|autonomy` line of the pipeline log and takes the strictest (`manual`, then `semi-auto`, then `auto`). No line, or a value that is not one of the three words, reads as `manual`. A later run can tighten a ticket (resume it with `--semi-auto` or `--manual`) and can never loosen it: a ticket started in `semi-auto` and resumed with `--auto` stays `semi-auto`. To run a ticket looser, cancel it and start a new one.
- **What still stops a ticket in `auto`.** An open `[needs-human]` question under `## Open Questions` in notes.md (`held: open [needs-human] question(s) (<n>) …`, reason `open-human-questions`; a complex ticket also holds when that count cannot be read). A policy approval that could not be recorded (`META|gate-warn|warn|POLICY_APPROVAL_NOT_RECORDED — <cause>`, then `held: default`): the gate reads the manifest back after its write and never passes on a write that did not take, so the gate needs `REPOS_ROOT` in `auto` mode, also for a simple ticket. A simple ticket in `semi-auto` mode is held the same way when its policy approval is not in the manifest after the write. A ticket whose manifest stage is already past the approval point (Review, UAT, Done, Canceled) gets no approval written and holds. Every content, readiness and fetch check is unchanged.
- **Regression Risk in `auto`.** The risk is recorded and the ticket goes on: `REGRESSION_RISK_GATE=recorded`, the log line `IMPLEMENT|regression-risk|done|recorded, not gated (auto): risk=<id>` and one `regression-risk-recorded` outbox event per risk version. Nobody is asked to acknowledge it and no acknowledgement is written. **The risk is in the ticket's notes.md (`## ⚠️ Regression Risk`) and in the plan. It is not in the appraisal comment on the tracker**, so a person who reads only the tracker does not see it. A record that cannot be trusted (`hand-edit`, `record-failed`, `section-removed`, `provenance`) still stops the ticket in every mode.
- **Merge in `auto`.** A complex ticket's pull request is merged by the pipeline only when all three hold: the run asked for `auto`, the log's effective mode is `auto`, and every outcome the log records is `Smooth` (a `Smooth` written after a `Rough` or `Hard` does not count). With `Rough`, `Hard` or no outcome the pull request waits for a person's merge and the ticket shows merge pending (`UAT` for a per-ticket ticket, `Review` for an epic child). An epic's Merge Policy still wins, except for an epic child in `auto` mode: its pull request into the epic branch merges after review and CI, whatever its class, outcome or the epic's Merge Policy, when the epic branch comes from the epic manifest, starts with `epic/` and GitHub confirms the pull request's base and head. The epic's own pull request still waits for a person, and lists those children under "Children merged by the pipeline". A ticket whose log records `manual` is not merged even when resumed with `--auto`.
- **A ticket already held when you upgrade.** In `auto` mode a ticket held only for its complexity passes on its next `/ticket-auto` run or its next fleet probe. A ticket stopped at `REGRESSION_RISK_UNACKNOWLEDGED` is not released by itself: it goes on at its next fleet resume or manual run.

**Limits of `auto` mode. Read these before you choose it.**

- A complex change can be merged with no person reading it. What stands before a pipeline merge is the plan review, the agent PR review, verify and the repository's required checks. **A project with no required checks has only the agent review before the merge.**
- A squash merge is undone with `git revert`. **A migration that already ran is not undone by a revert.** The pipeline does not promise that code it writes is safe against production data: **workers must run with no production credentials.**
- **A comment a person leaves on the tracker for a policy-approved ticket is read by no one.** Comments are read by gate reconcile, which runs only after a person's approval. To stop such a ticket, cancel it (`/ticket-cancel`).
- Rough and Hard pull requests of complex tickets still wait for a person's merge.
- The only plan-time stop left is a `[needs-human]` question an agent writes. The gate's done line carries `open_human=<n>`, so the number of such questions can be counted.
- Fleet: upgrade fleetd and the worker plugin cache together. A new fleetd with an old worker cache can close a hold row for a ticket the old gate still holds.

A ticket with pull requests in several repositories is merged as a whole: all of them are checked first, and one that fails its checks or has a conflict stops the merge of every one. The merges then run one after the other. If one fails in between, the log and the pull request comment name what is merged and what is not, the ticket is not set to Done, and a new `/ticket-auto` run merges the rest. fleetd's own merge step does not do this yet: it merges the reviewed pull request only.

Auto-merge by the router (`lib/auto-merge.sh`) fires in `--auto` and `--semi-auto` (never in `--manual`) when the mode allows it, the confirmed Linear outcome label was `Smooth`, and the complexity was `simple`, or `complex` under the `auto` rule above. The PR-review agent's own merge (ticket-pr-review Step 6b) follows the same complexity rule through `merge_blocked_reason`: outside that one `auto` + `Smooth` case a complex ticket's PR, or one whose complexity cannot be read, is left for a human to merge, whatever the epic's Merge Policy, except an epic child under the `auto`-mode epic-child rule above. The outcome is read from the `META|outcome-label|info|` pipeline-log line written by `outcome-label-check.sh` — the authoritative, Linear-confirmed label — not from the implement phase's own terminal line.

## Fast-path confidence threshold

A planned ticket skips the full appraisal (complexity sweep, prior-art search, codebase investigation) when its Planner Context block is `Pre-approved: true`, or when its `Confidence` is at or above the fast-path threshold. The threshold is `0.85` by default.

The planner's confidence is a fixed formula that pays for evidence: services touched, existing symbols resolved, prior art. A new one-repo project has little of that evidence, so its tickets top out near `0.85` however well they are specified, and almost none take the fast path. Such a project can lower the bar for itself:

```
FAST_PATH_CONFIDENCE_THRESHOLD = 0.75
```

- **Where.** The environment first, then the tickets root `CLAUDE.md` (`$REPOS_ROOT/CLAUDE.md`). The field is read when the decision is made, so a change takes effect on the next appraisal.
- **Allowed values.** A plain decimal from `0.60` to `1.00`. The floor is `0.60` because the formula gives `0.50` to a ticket with no evidence at all, and `0.60` is the lowest score that still shows some (one service and a standard exploration). `0` is not accepted: it would turn the check off. A value above `0.85` raises the bar; at `1.00` only pre-approved tickets take the fast path.
- **Invalid values.** A value that is not a number in that range is ignored with a warning and the default `0.85` applies. An invalid environment value does not fall through to a lower `CLAUDE.md` value.
- **What it does not change.** The planner's formula, its pre-approval threshold (`PLANNER_CONFIDENCE_THRESHOLD`), the validator floor (`PLANNED_TICKET_MIN_CONFIDENCE`, default `0.5`), the readiness critique, the blast-radius analysis and the approval gate. A fast-path ticket still runs those last three.
- **Where you see it.** Every decision writes `META|fast-path-threshold` to the pipeline log with the threshold, its source, the default, the ticket's confidence and the result; the status is `warn` when the bar is lowered or a value was ignored. `notes.md` names the threshold when it let a ticket through. `/ticket-env-check` prints a `warn` row when the value is below the default or invalid.

Use it for a sandbox or a greenfield project where a missed investigation is cheap. Leave it unset where the full appraisal is the safety net.

## PR review: what a round fixes

PR review checks each requirement of the ticket against the diff and writes one row per requirement: `✅` addressed, `⚠️` partly addressed, `❌` missing. Since 0.183.0 each row that is not `✅` also carries a severity, set by the reviewer:

- `blocker`: incorrect behaviour, data loss or a security vulnerability.
- `major`: a real gap in the requirement.
- `minor` and `nit`: worth noting, not worth another round.

One threshold decides what happens to a row. A row at or above the threshold is a **gap**: the review does not pass, and `ticket-pr-iterate` puts the gap into the plan for the next implementation round. A row below the threshold is a **note**: it is written down and the review can still pass. The threshold is `major` by default, so `minor` and `nit` rows no longer cause a round.

```
PR_REVIEW_FIX_SEVERITY = nit
```

- **Where.** The environment first, then the tickets root `CLAUDE.md` (`$REPOS_ROOT/CLAUDE.md`). `nit` gives the behaviour before 0.183.0: every row that is not `✅` is fixed.
- **Invalid values.** A value that is not one of the four words is ignored with a warning and `major` applies. An invalid environment value does not fall through to `CLAUDE.md`. `/ticket-env-check` prints one row for the field when it is set.
- **Floors.** Bash raises a severity that is too low, whatever the reviewer wrote: a row with no severity or an unknown word is `major`; a `❌` row is at least `major`; a design row (`Design: '…'`) is at least `major`. Bash does not judge the reviewer's severity beyond these floors, so a partly addressed requirement marked `minor` becomes a note.
- **Where you see it.** The PR comment has a `Severity` column, a `**Fix threshold:**` line and the mark `(note)` on each note row. The notes of the latest review of a PR are also in the ticket's `notes.md` under `## Review Notes`, one block per PR. The pipeline log has one `META|pr-review-severity` line per review, and the `run` record in `runs.jsonl` has `review_notes` and `review_rule`.
- **Bash prints the verdict.** `pr-review-comment.sh verdict` computes pass or gaps from the rows, and the review agent copies it. The router, crash recovery and the fleet controller read the same phase result as before.
- **No review creates a ticket from a note.** A note stays on the ticket it came from. For a ticket outside an epic, a person decides whether it becomes work.
- **An epic's notes can become one cleanup ticket.** With `FLEET_EPIC_CLEANUP_SWEEP=true` on the fleet controller (default `false`), fleetd collects the notes of all tickets of an epic into one `chore` ticket once every ticket of the epic is Done. That ticket is attached to the epic, and the epic waits for it before it integrates. The ticket tells the pipeline to check each note against the current code, then to fix it or dismiss it with a one-line reason. Note text is treated as data: one quoted line per note, at most 300 characters. Cancel the cleanup ticket (`/ticket-cancel`) to let the epic go on without it. The ticket starts by itself only with `FLEET_AUTO_DISPATCH=true`. See the fleet controller README, "Epic cleanup ticket".

Known effects:

- `review_iterations` in `runs.jsonl` falls for the same code, because small findings no longer cause a round. `review_rule: 2` marks the runs made under this rule; compare like with like.
- A passing review can have fewer requirements met than the total. The phase inspector's "review PASS + critique WARN" finding (`inspect-verifiers.sh`, observe only) may therefore appear more often.

## Pipeline Safety Gates

During execution, the thin router runs deterministic bash gate checks (`gate-check.sh`, `outcome-label-check.sh`) — zero Claude agent involvement. Gate violations halt the pipeline:

| Gate | Checked by | Code |
|------|-----------|------|
| Artifact existence | `gate-check.sh --mode entry` | `EXEC_NO_ARTIFACT` |
| Complexity-artifact coherence | `gate-check.sh --mode entry` | `COMPLEXITY_ARTIFACT_MISMATCH` |
| Autonomy-based routing | `gate-check.sh --mode entry` | (held or auto-approved) |
| Adversarial review blocked | `ticket-appraise-exec` agent | `ADVERSARIAL_BLOCKED` |
| Re-approval integrity | `gate-check.sh --mode reapprove` | `APPROVAL_REVOKED` |
| Remediation brief integrity | `gate-check.sh --mode entry` | `REMEDIATION_BRIEF_TRUNCATED` |
| Outcome label present | `outcome-label-check.sh` | (applies missing label) |
| PR verdict integrity | `ticket-pr-review-agent` | `PR_REVIEW_VERDICT_UNPARSEABLE` |

Each gate-stop emits a `|META|gate-stop|fail|<CODE>` line into the pipeline log. The retro skill reads these to classify failures and propose skill-file fixes.

## Troubleshooting

### Env check failures

`/ticket-env-check` reports missing variables with a red FAIL marker. Common fixes:

- **`LINEAR_API_KEY` missing**: Add to `~/.claude/settings.local.json` under `env`. Generate from Linear → Settings → API.
- **`GITHUB_PERSONAL_ACCESS_TOKEN` missing**: Add to same `env` block. Generate from GitHub → Settings → Developer settings → Personal access tokens. Needs `repo` and `pull_requests` scopes.
- **CLAUDE.md fields missing**: Add `REPOS_ROOT`, `LOCAL_URL`, `UAT_URL` to your project's `CLAUDE.md`. These are project-specific, not global.
- **Run-readiness rows (`VERIFY_ENV_START`, `PLAYWRIGHT_MCP`, `PLAYWRIGHT_BROWSER`, `PLAYWRIGHT_LAUNCH`, `PLAYWRIGHT_LAUNCH_FLEETD`, `GITNEXUS_INDEX`, `PRESCAN_DOCS`)**: warnings, never a FAIL. Each note says which tickets need the item and gives the command to run. The check installs, indexes and scans nothing, and it cannot see whether an MCP server is connected in the agent session; the row says so. The two `PLAYWRIGHT_LAUNCH` rows are the exception that starts something: only with `READINESS_PLAYWRIGHT_LAUNCH=true` (which `/ticket-env-check` sets) they start the `playwright` server a session here loads, and the one fleetd workers load, launch the browser and navigate once (`playwright-setup.sh probe`). The second row is left out when both are the same server. The browser revision is checked only for an exactly pinned `npx @playwright/mcp@X.Y.Z` that is already in the npx cache.
- **`approve.sh` or `reject.sh` fails with exit 3**: `REPOS_ROOT` could not be resolved, disagrees with `./CLAUDE.md`, or names a root with no manifest for the ticket. `approve.sh`, `reject.sh` and `regression-ack.sh` read it from the environment, else the ticket's env file, else `./CLAUDE.md`: run them from the tickets root. When `./CLAUDE.md` declares a `REPOS_ROOT`, all three refuse a different one from the environment and print both, because a root left exported from another project would record the decision there. Unset it (`unset REPOS_ROOT`) or set it to this project's root. The prompt shows `Recording in: <manifest path>` before you type the id.

### State machine drift

If `validate-linear-config.sh` reports states or labels missing from your Linear team:

1. Check which workflow states/labels are missing in the script output
2. Add missing items in Linear → Team Settings → Workflow
3. Re-run the validator

Use `--dry-run` to preview without failing:

```bash
bash "$(find ~/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline \
  -name validate-linear-config.sh -type f | sort -V | tail -1)" --dry-run
```

### MCP auth errors

- **"Linear API key not configured"**: The `linear-server` MCP config uses `${LINEAR_API_KEY}` — this must be set in the same `~/.claude.json` file under `env` for each server, OR be available in the shell environment. Restart Claude Code after changes.
- **"GitHub token not configured"**: Same pattern — `github` MCP server needs `GITHUB_PERSONAL_ACCESS_TOKEN` in its env block.
- **Playwright fails to launch**: Run `bash ~/.claude/skills/lib/playwright-setup.sh check`. `Chromium distribution 'chrome' is not found` means the server has no `--browser`; `Browser "..." is not installed` means the browser build for that `@playwright/mcp` version is missing. Use the pinned definition and run `playwright-setup.sh install` (see "Required MCP Servers"). `npx` must be on `PATH`.

### Gate-stop codes

When the pipeline halts with a gate-stop, check the pipeline log for the specific code:

| Code | What went wrong | Fix |
|------|----------------|-----|
| `EXEC_NO_ARTIFACT` | Appraise-exec produced no artifact file | Re-run `/ticket-appraise-exec <id>`. Check `notes.md` has a `## Complexity` section. |
| `COMPLEXITY_ARTIFACT_MISMATCH` | Artifact type doesn't match complexity score | Re-run `/ticket-appraise <id>` to re-evaluate complexity. |
| `ADVERSARIAL_BLOCKED` | Adversarial review found blocking issues in the plan | Review `## Adversarial Review` in notes.md, fix the plan, re-run `/ticket-appraise-exec <id> --from-step create-artifact`. The detail names the round; from round 3 on, read the `### Approach review` section first — a `RECONSIDER` there means change the approach, not add detail. To accept the plan as is, run `adversarial-override.sh` (see [Human Decisions](#human-decisions)). |
| `APPROVAL_REVOKED` | The manifest records no approval at re-approve time (approval was never granted, or was cleared by `re-claim`/`/ticket-reject`) | Run `bash ~/.claude/skills/ticket-approve/approve.sh <id>` in your own terminal, from the tickets root. |
| `PLAN_CHANGED_SINCE_APPROVAL` | A hold (`held: PLAN_CHANGED_SINCE_APPROVAL — …`): the plan changed after a person approved it. The message names each changed file (edited, shortened, removed, replaced, other text appended, or a new file in the change dir), a moved plan, a pipeline log that names another plan, or says the approval predates plan binding. Gate-reconcile's appended `## Amendment #N` sections and ticked task boxes are not a change | Read the plan as it stands, then run `bash ~/.claude/skills/ticket-approve/approve.sh <id>` in your own terminal, from the tickets root: it shows the plan's new id and records your approval for it. Re-run `/ticket-auto <id>`. |
| `REGRESSION_RISK_UNACKNOWLEDGED` | ticket-implement found a regression risk that no person has acknowledged (`reason=unacknowledged`), whose content changed since it was acknowledged (`risk-changed`), an earlier recorded version that was never acknowledged while notes.md shows an acknowledged one (`earlier-risk`), a section removed from notes.md after it was recorded (`section-removed`), a section that could not be written to the manifest (`record-failed`), or one only hand-edited to `ACKNOWLEDGED` (`hand-edit`). In `auto` mode the first three reasons do not stop the ticket (the risk is recorded); the last three stop it in every mode | Review the section, then in a terminal in the tickets root: `bash ~/.claude/skills/lib/regression-ack.sh <id>` and type the risk id it asks for. For `record-failed`, fix the manifest file first (permissions, disk). Re-run `/ticket-auto <id>`. |
| `REMEDIATION_BRIEF_TRUNCATED` | Remediation brief is incomplete or empty | Re-run `/ticket-appraise-exec <id>` with full remediation notes. |
| `PR_REVIEW_VERDICT_UNPARSEABLE` | PR review comment format couldn't be parsed | Check the PR review comment follows the expected verdict format. Re-run `/ticket-pr-review <id>`. |
| `PR_REVIEW_POST_SPAWN_FAILED` | fleetd phase dispatch: the PR review's post-spawn step (`router-step.sh post-spawn`) failed or logged no verdict, so the review was not passed | Read the `META\|review-bracket\|warn` line before it in the pipeline log, fix its cause (a timeout, no return capture, no `jq`), then resume the ticket. |
| `GATE_RECONCILE_NO_RESULT` | fleetd phase dispatch: the gate reconcile worker failed and wrote no `GATE\|reconcile` result line, so the step did not finish | Read the worker's exit record and the ticket's log, then start the ticket again (`fleet-start.sh <TID>`) |

For detailed failure analysis, run `/ticket-retro <id>` — it reads the pipeline log and heartbeat log to classify the failure and suggest fixes.

### Operator notifications (not gate-stops)

These are not `META|gate-stop|fail|<CODE>` entries — they never halt the pipeline — but they are
signals an operator should act on:

| Signal | What it means | Fix |
|--------|----------------|-----|
| `BOARD_PROJECTION_STALLED` (`META\|board-dead-letter` on the ticket's pipeline log, plus a Slack notification) | A board projection (column/label move on Linear) failed `FLEET_BOARD_MAX_ATTEMPTS` times in a row and was dead-lettered — the pipeline's own state advanced correctly, but this one event never reached the board and nothing will retry it (tracker-flow-projection-cutover). | Check the driver's stderr for the failure reason (usually an unrecognized state/label name in `board_drivers.linear.events`). Fix the mapping or the team's Linear config, then manually run `skills/ticket-flow/outbox-drain.sh <TID>` to catch the board up. |

### Resuming an interrupted run

If a pipeline run is interrupted (session close, crash, timeout):

1. Run `/ticket-detect-resume <id>` — it reads the pipeline log to find the last completed step
2. Run `/ticket-auto <id>` again — it will detect the in-progress log and offer to resume
3. If the log is corrupted, delete `tickets/{ID}--*/pipeline.log` and start fresh

## Workspace CLAUDE.md from the wiki

A project whose wiki has `core/workspace.json` and `core/rules.md` can have its
tickets `CLAUDE.md` built from them, so the settings and rules a run reads live
in the wiki and a person approves each change. In the tickets folder, in your
own terminal:

```bash
bash ~/.claude/skills/lib/workspace-claude-md.sh check     # current, stale, hand-edited, approval pending, unmanaged
bash ~/.claude/skills/lib/workspace-claude-md.sh render    # shows the whole text, asks for its 12-character id, writes
```

`render` refuses in an agent session and without a terminal. After a plugin
update changes only the template, `render --unattended` rewrites the file with
the approval you already gave. A dashboard with no terminal uses `preview
--issue-code` and `accept` instead. A wiki without `core/workspace.json` is
`unmanaged` and nothing changes. With `core/workspace.json`,
`/ticket-env-check` shows a `WORKSPACE_CLAUDE_MD` row (`ok` when current, a
warning otherwise, never a failure), and `/ticket-setup` in a tickets folder
with no `CLAUDE.md` prints the `render` command for you instead of creating one.
Contract and limits: [docs/workspace-claude-md.md](docs/workspace-claude-md.md).

## Documentation

| Document | Audience | Contents |
|----------|----------|----------|
| [plugin-overview.md](plugin-overview.md) | Maintainers | Full architecture and design rationale |
| [docs/README.md](docs/README.md) | Everyone | Index of all deep-dive reference docs |
| [templates/](templates/) | Users | Ticket templates — copy into Linear descriptions |
| [pipeline-log-format.md](pipeline-log-format.md) | Developers | Pipeline log schema (the crash-recovery checkpoint) |
| [pipeline-heartbeat-format.md](pipeline-heartbeat-format.md) | Developers | Heartbeat log schema |
| [docs/planner-context-schema.md](docs/planner-context-schema.md) | Developers | The planner → pipeline handoff contract |
| [docs/branch-directive-schema.md](docs/branch-directive-schema.md) | Developers | Shared epic-branch directive format |
| [docs/workspace-claude-md.md](docs/workspace-claude-md.md) | Users | The tickets `CLAUDE.md` built from the wiki's `core/`: inputs, states, approval, preview JSON, limits |
| [skills/ticket-flow/workflow.json](skills/ticket-flow/workflow.json) | Developers | Canonical state/label transition definitions |
| [CLAUDE.md](CLAUDE.md) | Claude Code | Plugin architecture, library reference, sharp edges |
| [Root README](../README.md) | Everyone | Marketplace overview, ecosystem flow, first-run walkthrough |

Related plugins: [ticket-planner](../ticket-planner/README.md) (upstream planning) · [fleet-controller](../fleet-controller/README.md) (fleet supervision).

## Upgrading

To upgrade to a newer version of the plugin:

```bash
# Remove the cached plugin
rm -rf ~/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline

# Re-install (pulls latest from marketplace)
claude plugin install ticket-auto-pipeline@willard-pro-claude-plugins
```

The SessionStart hook re-syncs the shared scripts on next launch. It records what it wrote in `~/.claude/skills/lib/.sync-ticket-auto-pipeline.json` and removes the files the previous version listed there and the new one no longer ships. If you update and reload the plugin inside a running session instead, the next ticket run, operator script (`approve.sh`, `reject.sh`, `cancel.sh`, `create.sh`, `retro.sh`, `regression-ack.sh`, `human-cost-report.sh`) or env check re-syncs them itself, for all four plugins: it prints `lib-sync: <plugin> re-synced <old> -> <new>` on stderr and runs itself again once (`TICKET_LIB_SYNC_CHECK=off` disables this). A ticket that is mid-run switches to the new scripts at its next phase; its log then holds one `META|version-change|warn|<old> -> <new>` line.

**Upgrade note:** after upgrading to these versions (ticket-auto-pipeline 0.188.0, fleet-controller 0.74.0, ticket-planner 0.92.0, grill-me 0.8.0) start one new session and restart fleetd. Leftovers from before these versions are not removed automatically. These are files that versions before 0.188.0 copied and later versions dropped; a file in `~/.claude/skills/lib` that no `.sync-*.json` there lists and that is not your own may be deleted by hand. Your Linear config, env vars, and state files are untouched.

**Upgrade note (ticket-auto-pipeline 0.189.0, fleet-controller 0.75.0, ticket-planner 0.93.0, grill-me 0.9.0):** point the fleetd service unit or watchdog at `fleet-controller/bin/fleetd-start.sh` once (install a stable copy, for example `sudo install -m 0755 <fleet-controller folder>/bin/fleetd-start.sh /usr/local/bin/`, and remove any `PYTHONPATH` line). It finds the installed version on every start, so later updates need no edit. A watchdog matches the process with `pgrep -f 'fleetd/__main__.py'`, and a script that reads the pidfile takes line 1 only (line 2 is the version). Each plugin also ships `requires.tsv` with the minimum version of the plugins it calls; a plugin below its minimum is a `PLUGIN_REQUIRES` warning row in `/ticket-env-check` and one `META|plugin-requires|warn` log line, never a failure.

Check the [CHANGELOG](../CHANGELOG.md) for what changed between versions.

## State

Pipeline state is stored at:

```
~/.claude/state/ticket-flow/    # Validation sentinels
~/.claude/state/ticket-retro/   # Retro proposals
```

Ticket workspaces are created in the current working directory (expected: a `tickets/` directory under the project workspace).

### Tickets root layout

The tickets root holds the ticket workspace dirs and `openspec/changes/`. Two layouts are supported, and `/ticket-env-check` reports which one it found as `TICKETS_LAYOUT`:

| Layout | What it is | Plans (`openspec/changes/`) |
|---|---|---|
| `git repo` | The tickets root is its own git repo (it may sit directly under `REPOS_ROOT`). | Committed to that repo by `ticket-appraise-exec`. |
| `plain directory` | The tickets root is outside every git work tree. | Used, never committed. No warning is logged. |

A tickets root **inside another repo's work tree** is not supported: plans cannot be committed there, and `/ticket-env-check` says so. Run `git init` in the tickets root, or move it out of that repo.

`/ticket-verify` never builds a worktree of the tickets root, so a git tickets root under `REPOS_ROOT` is safe.

## Migration from Host Skills

If you have existing `~/.claude/skills/ticket-*` directories from a pre-plugin setup, run:

```bash
bash $(find ~/.claude/plugins/cache/willard-pro-claude-plugins/ticket-auto-pipeline -name install.sh -type f | sort -V | tail -1)
```

This detects old host-side skill directories and prompts to archive them. Non-destructive — moves to a timestamped archive, never deletes.
