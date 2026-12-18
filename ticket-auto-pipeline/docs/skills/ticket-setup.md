# ticket-setup

> Creates the local workspace for a Linear ticket -- fetches issue data, derives the directory path, creates the directory structure, and writes context.md and a minimal notes.md. Returns the ticket dir path and key issue fields for the calling skill to continue. Used internally by ticket-appraise and ticket-reproduce. Also callable directly if you just want to scaffold a ticket workspace.

**Private helper** -- not intended for direct invocation by end users. Called internally by [`/ticket-appraise`](ticket-appraise.md) at Step 1 and [`/ticket-reproduce`](ticket-reproduce.md) at Step 1.

## What it does

Scaffolds the local workspace for a Linear ticket. Fetches issue data, derives the directory path from ticket ID and title slug, creates the directory under the tickets root, and writes two files: `context.md` (ticket scope, labels, comments snapshot) and a minimal `notes.md` stub. Also handles project readiness checks: validates the environment, detects the project root, checks CLAUDE.md exists, and optionally bootstraps GitNexus indexing. Returns a JSON summary with ticket_dir, title, status, and other key fields for the calling skill.

**Reference file (skill-progressive-disclosure):** Step 0.4, which initializes a missing CLAUDE.md (0.4a GitNexus, 0.4b existing code, 0.4c empty-project `claude init`), lives in `skills/ticket-setup/references/project-init.md`. SKILL.md reads it only when CLAUDE.md is missing at the project root. A run in a project that already has a CLAUDE.md, which is every pipeline run, never reads it. If the file cannot be resolved, the skill stops and does not initialize CLAUDE.md from memory. The reference's first check (Step 0.4.0, workspace-claude-md): when `WIKI_ROOT/core/workspace.json` exists, the tickets CLAUDE.md is generated from the wiki, so the skill initializes nothing, prints `bash ~/.claude/skills/lib/workspace-claude-md.sh render` for a person to run in their own terminal, and stops. It never runs the generator. Steps 0.1–0.3 and 0.5 stay in SKILL.md.

## Trigger

**Slash command:** `/ticket-setup <TICKET-ID>`

**Natural language:** (called programmatically by other skills, also callable directly)

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Ticket ID | CLI argument | Yes |
| LINEAR_API_KEY | Environment variable | Yes |
| CLAUDE.md | Project root | Yes |
| --from-auto flag | CLI | No |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| context.md | {ticket-dir}/context.md | Ticket metadata snapshot |
| notes.md | {ticket-dir}/notes.md | Minimal stub with Status and Session Log |
| Ticket directory | {tickets_root}/{ID}--{slug}/ | Full workspace directory |
| JSON summary | stdout | ticket_dir, url, title, status, project, epic, existing |

## How it works

```mermaid
flowchart TD
    A[Start: /ticket-setup] --> B[Step 0: Project readiness]
    B --> C[Validate environment]
    C --> D[Detect project root]
    D --> E{CLAUDE.md exists?}
    E -->|Yes| F[Step 0.5: GitNexus check]
    E -->|No| G[Read references/project-init.md<br/>Initialize CLAUDE.md]
    G --> F
    F --> H[Run setup.sh]
    H --> I[Fetch Linear issue]
    I --> J[Create directory]
    J --> K[Write context.md]
    K --> L[Write notes.md stub]
    L --> M[Post-script verify]
    M --> N{Both files exist?}
    N -->|No| STOP[Exit 1]
    N -->|Yes| O[Emit JSON summary]
```

## Related skills

- [`/ticket-appraise`](ticket-appraise.md) -- primary caller; consumes workspace for investigation
- [`/ticket-reproduce`](ticket-reproduce.md) -- secondary caller; consumes workspace for bug reproduction
- [`/ticket-env-check`](ticket-env-check.md) -- environment validation (subsumed by Step 0)
