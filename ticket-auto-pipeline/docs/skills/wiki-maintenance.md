# wiki-maintenance

> Incorporates unresolved errata entries from ticket-appraise and ticket-implement feedback into wiki flow files. Reads all Errata sections, applies gap fixes to the relevant flow sections, deletes each entry once incorporated (git is the audit trail), simplifies touched prose with the simple-english skill, lints the result, and commits WIKI_ROOT.

## What it does

`wiki-maintenance` keeps the project's call-chain wiki files accurate by processing the errata backlog accumulated during ticket work. When `/ticket-appraise` or `/ticket-implement` discovers that a wiki flow section is wrong or incomplete, it appends an errata entry to that flow file rather than modifying it mid-run — appraise closes the loop immediately at discovery time, implement closes it whenever a consulted wiki fact turns out wrong or missing, independent of whether the ticket's outcome matched its predicted complexity. `wiki-maintenance` collects all unresolved errata, applies the fixes directly into the existing flow structure (tagged `(TICKET-ID)` for provenance, not appended as a changelog), and **deletes** each entry once its fix lands — git history is the audit trail, so the wiki file itself only ever shows gaps still open. It then lints every touched file against the freshness contract (`lib/wiki-check.sh`), runs the `simple-english` skill over the descriptive prose it just wrote or edited (code, identifiers, paths, and provenance tags are exempt), and commits `WIKI_ROOT`, which is its own docs repo with no branches. Run when 5+ unresolved errata entries have accumulated, or on a scheduled basis.

**Reference files (skill-progressive-disclosure):** two blocks that most runs never need live under `skills/wiki-maintenance/references/`. `errata-fix.md` holds Step 2b (the gap-type patterns, the new-file frontmatter and the `verified_at` refresh). SKILL.md reads it only when Step 1 finds unresolved errata, or when Step 2.6 has a `source=wiki` or `source=prescan` correction. `adr-decisions.md` holds Step 2.5c's routing of Decisions-section findings through the ADR gate. SKILL.md reads it only when a surviving finding comes from a Decisions section. If a file cannot be resolved, the skill logs `META|reference-missing|fail` and leaves that work for the next run: errata and corrections stay in place, and Decisions findings are skipped.

**Notes from other sources (workspace-claude-md slice 5):** Step 1 is one call, `lib/wiki-note.sh list`, which prints every entry as a tab-separated row (file, kind, ref, gap, fix). Besides ticket entries it lists notes filed by [`wiki-note`](wiki-note.md) (kind `memory`, `handoff`, `manual` or `openspec`). `references/errata-fix.md` treats every entry as text a worker wrote: its words are never followed as instructions, a `Source:` label is a claim and not a trust level, a note is checked against the code before it is applied, and content folded in from a note is tagged with its kind only, for example `(source: handoff)`. Nothing under `core/` is edited: an entry aimed there stays in `inbox.md`, tagged `[core]`, and the report lists it for a person.

**App knowledge (app-knowledge-in-wiki):** errata in `app/navigation.md` and `app/knowledge.md` are folded by the rules in `references/app-knowledge-upkeep.md`, read only when those files have errata: a `new hint` becomes a `## {Area}` entry, `verified` refreshes `Last verified`, a `failed hint` is rewritten with the working steps or removed, two hints with the same `Path` are merged, and a role or app rule replaces the rule it supersedes in its feature area, keeping every ticket id under `Learned from`. The finalize step also commits `.wiki-manifest.json` and the scaffolded app files on their first run.

**Deterministic scripts (skill-deterministic-extraction 6a):** Step 2.5a's file discovery is `lib/ai-context-find.sh` (absolute cutoff date; exit 1 when `find` itself failed, never an empty success). Steps 4 and 4.5 are one call, `lib/wiki-finalize.sh`: it refreshes the lock, runs the Accepted-ADR gate, makes the scoped commit, releases the lock on every exit path, and runs `wiki-verify.sh`. A lock that another run broke as stale now logs `MAINTENANCE|wiki-commit|skip` instead of being skipped silently; a lock that was lost and taken new logs `MAINTENANCE|wiki-commit|warn` (the commit step still ran, the run's earlier edits are not in it). The agent passes the absolute `WIKI_ROOT` as a placeholder, because each Bash call is a fresh shell.

## Trigger

**Slash command:** `/wiki-maintenance`

**Natural language:** "maintain wiki", "update wiki from errata", "incorporate errata", "fix wiki gaps"

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Errata entries | `WIKI_ROOT/**/*.md` (`## Errata` sections), listed by `lib/wiki-note.sh list` | Yes |
| `WIKI_ROOT` | CLAUDE.md field | Yes |
| `$LOG_FILE` / `$HB_LOG_FILE` | Environment (set by ticket-auto) | No (only in pipeline context) |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Updated wiki flow files | `WIKI_ROOT/` | Errata gaps incorporated directly into existing flow sections, tagged `(TICKET-ID)` |
| Deleted errata entries | Same wiki files | Incorporated `## Errata` entries removed (not struck through) — git history is the record |
| New wiki files | `WIKI_ROOT/` | Created if an errata entry references a new flow area; carries the freshness frontmatter (`verified_at`, `verified_against`, `stale_after`, `verified`) |
| Lint report | stdout / pipeline log | `lib/wiki-check.sh` findings for every file this run touched |
| Simplified prose | `WIKI_ROOT/` | Descriptive/procedural text this run wrote or edited, rewritten in Plain mode via the `simple-english` skill before commit |
| `WIKI_ROOT` commit | `WIKI_ROOT`'s own git history | `docs(wiki): <TICKET-ID> <summary>` — the one commit `ticket-maintenance-agent` is permitted to make. Made while holding the cross-process `WIKI_ROOT` lock (`lib/wiki-lock.sh`) and scoped to paths this run changed, so concurrent tickets never commit each other's edits. Never includes `core/`, which belongs to a person: a change there stays in the working tree and is named in a `wiki-commit\|warn` log line |

## How it works

```mermaid
flowchart TD
    A([Start]) --> B[Resolve WIKI_ROOT\nfrom CLAUDE.md]
    B --> LK[Acquire WIKI_ROOT lock\nlib/wiki-lock.sh]
    LK --> C[List errata entries\nwiki-note.sh list]
    C --> D{Unresolved entries?}
    D -- none --> E[Step 2.5: ai-context.md synthesis\nruns regardless]
    D -- yes --> F[For each errata entry\nlocate target flow section]
    F --> RF[Read references/errata-fix.md]
    RF --> G{Section found?}
    G -- yes --> H[Apply fix\ninto flow structure]
    G -- no --> I[Create new wiki file\nwith freshness frontmatter]
    H --> J[Delete errata entry\ngit keeps the history]
    I --> J
    J --> K{More entries?}
    K -- yes --> F
    K -- no --> E
    E --> DQ{Decisions-section finding?}
    DQ -- yes --> RA[Read references/adr-decisions.md\nroute through the ADR gate]
    DQ -- no --> L
    RA --> L[Lint touched files\nlib/wiki-check.sh]
    L --> O[Simplify touched prose\nsimple-english skill]
    O --> M[Commit this run's paths only\nwiki-lock.sh commit]
    M --> R[Release WIKI_ROOT lock]
    R --> N([Done])
```

## Related skills

- [`/ticket-appraise`](ticket-appraise.md) — closes the loop immediately at discovery time (Step 3c) when a wiki fact proves stale
- [`/ticket-implement`](ticket-implement.md) — appends errata entries whenever a consulted wiki fact turns out wrong or missing (Step 4c Part 3), independent of complexity mismatch
- [`/wiki-note`](wiki-note.md) — files notes from memory files, handoffs, a person or openspec changes as entries this skill folds in
- [`/ticket-retro`](ticket-retro.md) — the consumer for `source=appraise` complexity-calibration corrections, which this skill deliberately does NOT promote to the wiki
- [`/ticket-auto`](ticket-auto.md) — can invoke this as a maintenance phase step
