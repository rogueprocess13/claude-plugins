# ticket-prescan

> Pre-scan a repository to build durable agent-knowledge artifacts under REPOS_ROOT/.ticket-auto/. Runs freshness gate, gitnexus indexing, multi-persona fan-out or incremental refresh, and corpus building. Produces per-repo docs consumed by ticket-appraise Step 3a.

**Deterministic script (skill-deterministic-extraction 6a):** `lib/prescan-run-repo.sh` runs Step 0 (`list`), Step 1 and the lock probe (`gate`), Step 4.0 (`corrections`), the scaffold-verify gate (`verify`) and Step 6 (`--write-meta`). The persona spawns and the gitnexus/claude-mem calls stay in the skill.

## What it does

Builds durable, freshness-tracked agent-knowledge docs per repo under `REPOS_ROOT/.ticket-auto/<repo-slug>/docs/`. A multi-persona agent fan-out produces distilled docs once; subsequent runs verify freshness deterministically via `prescan-check.sh` and only re-scan what changed. This replaces per-ticket codebase rediscovery with pre-built, verified knowledge — reducing appraise token costs and improving consistency.

Call manually via `/ticket-prescan [path]` or auto-invoked by the ticket-auto router before Step 1 when prescan docs are stale or missing.

## Trigger

**Slash command:** `/ticket-prescan [repo-path] [--force] [--with-qa]`

**Natural language:** prescan the repos, build agent knowledge, scan repo for pipeline, pre-scan codebase

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Repo path | User argument or REPOS_ROOT enumeration | No (defaults to all repos under REPOS_ROOT) |
| `REPOS_ROOT` | CLAUDE.md field | Yes |
| `--force` | Flag — bypass freshness gate | No |
| `--with-qa` | Flag — include qa-engineer persona | No |
| gitnexus MCP | MCP server | No (graceful degradation) |
| claude-mem MCP | MCP server | No (Tier 2 corpus fallback unavailable) |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| `meta.json` | `.ticket-auto/<slug>/meta.json` | Freshness marker: SHA, timestamps, schema version, scan count |
| `overview.md` | `.ticket-auto/<slug>/docs/overview.md` | Architecture overview (architect persona) |
| `processes.md` | `.ticket-auto/<slug>/docs/processes.md` | Execution flows and call chains (analyzer persona) |
| `security-surfaces.md` | `.ticket-auto/<slug>/docs/security-surfaces.md` | Auth surfaces, PII locations (security persona) |
| `services/*.md` | `.ticket-auto/<slug>/docs/services/` | Per-service docs (deterministic distiller) |
| `routes.md` | `.ticket-auto/<slug>/docs/routes.md` | API route table (deterministic distiller) |
| `INDEX.md` | `.ticket-auto/<slug>/docs/INDEX.md` | Lookup by Topic/Service tables (technical-writer) |
| `system.md` | `.ticket-auto/system.md` | Cross-repo FE→BE contract map |
| CLAUDE.md block | Repo `CLAUDE.md` | Managed `<!-- ticket-auto:agent-knowledge -->` block |
| Cross-repo row | `.ticket-auto/<slug>/docs/INDEX.md` | `\| Cross-repo \| {WIKI_ROOT}/index.md \|` row in Lookup by Topic, when `WIKI_ROOT` is configured |

## How it works

```mermaid
flowchart TD
    A[User invokes /ticket-prescan] --> B[Step 0: env-check + repo enumeration]
    B --> C[Step 1: prescan-check.sh per repo]
    C --> D{Freshness gate}
    D -->|fresh| E[Skip — one bash call]
    D -->|stale| F[Step 2: CLAUDE.md readiness]
    D -->|decayed/missing| G[Step 3: gitnexus index/refresh]
    F --> G
    G --> H{Cadence}
    H -->|missing/decayed/forced| I[Path A: Multi-persona fan-out]
    H -->|stale| J[Path B: prescan-docs.sh + targeted re-scan]
    I --> K[Wait for wave 1 agents]
    K --> L[Tech-writer synthesizes INDEX.md]
    J --> M[Scaffold-verify: prescan-verify.sh]
    L --> M
    M --> N[Step 5: Build claude-mem corpus]
    N --> O[Step 5.5: Build system.md]
    O --> P[Step 6: Write marker + wire CLAUDE.md]
    P --> Q[Step 7: PRESCAN_RESULT handoff]
```

## Without a person: a scan that a job runs

```bash
REPOS_ROOT=/srv/tickets bash <plugin>/lib/prescan-run-repo.sh scan /srv/tickets/my-repo --headless --model opus --effort high
```

One call per repository. It builds the same docs and the same `meta.json` as the first interactive scan, so the next freshness check says `fresh`. Differences:

- Each doc is its own `claude -p` call, which can read a private copy of the tracked files and write one file. No shell, web, MCP server, hook or settings file.
- Nothing is written into the repository. A missing `CLAUDE.md` stays missing, an existing `CLAUDE.md` or `AGENTS.md` is read as untrusted text, and the managed block is not added.
- All docs must pass `prescan-verify.sh` before any is published. After a failure the older docs and stamp are still there.
- A `stale` repository is scanned in full. The claude-mem corpus is not built; `--system-index` rebuilds `system.md`.
- `--out DIR` writes `docs/` and `meta.json` there instead, with no freshness check.
- Seven calls per repository, three at a time (`--jobs`), 30 minutes each at most (`--timeout`). `--budget` caps one call, not the scan.

The last line on stdout is the result:

```
PRESCAN_RESULT {"slug":"my-repo","status":"done","reason":"","docs_dir":"...","docs":["INDEX.md","..."],"sha":"...","cost_usd":1.9}
```

`status` is `done`, `failed` (with `reason`, exit 1), `skipped-fresh` or `skipped-locked`. Exit 2 is a wrong call and prints no result.

## Deterministic scripts (zero LLM tokens)

| Script | Purpose |
|--------|---------|
| `prescan-check.sh` | Freshness gate — missing marker, schema version, integrity, SHA ancestry, source changes, decay detection |
| `prescan-docs.sh` | Graph→markdown distiller — gitnexus JSON to `services/*.md`, `routes.md`, `processes.md`, `INDEX.md`. An existing `INDEX.md` is kept on a refresh: only rows of docs that are gone are dropped and rows of new docs added, so the technical writer's keyword rows stay |
| `prescan-route.sh` | INDEX.md keyword→file router — deterministic keyword matching for appraise Tier 1 consumption |
| `prescan-verify.sh` | Post-scan quality assertions — file existence, content quality, security warning, INDEX.md tables; a missing `ui-routes.md` is reported (`PRESCAN_VERIFY_UI_ROUTES=absent`), never a failure |
| `prescan-ui-routes.sh` | UI route map — Angular route files to `ui-routes.md` (path, component, authorities, source), written at the `verify` step with an INDEX.md row; other frameworks are logged as skipped |
| `prescan-wire-claude-md.sh` | Managed block injection — idempotent CLAUDE.md `<!-- ticket-auto:agent-knowledge -->` block, plus an idempotent `Cross-repo` row in INDEX.md's Lookup by Topic table when `--wiki-root` is given |

## Related skills

- [`/ticket-appraise`](ticket-appraise.md) — consumes prescan docs (per-repo, Tier 1 INDEX.md routing + Tier 2 corpus fallback) and `WIKI_ROOT` (cross-repo, loaded alongside prescan) in Step 3a
- [`/ticket-auto`](ticket-auto.md) — auto-invokes prescan before Step 1 if docs are stale/missing
- [`/ticket-setup`](ticket-setup.md) — Step 0 env-check and repo enumeration reused by prescan
