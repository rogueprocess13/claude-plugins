# wiki-note

> Files notes from a source that is not a ticket run (a memory file, a handoff, a person's note, a finished openspec change) into the project wiki as errata entries, one `lib/wiki-note.sh add` call per note, for wiki-maintenance to fold in later. Never edits a wiki page itself, never edits or deletes the source, never commits or pushes.

## What it does

`wiki-note` moves what a memory file, a handoff or a person knows into `WIKI_ROOT` by the route a ticket run uses for a gap: an entry under `## Errata`. The agent reads the source, keeps the facts a later ticket run would need, picks a page from the wiki's `index.md` (or the inbox, `inbox.md` at the wiki root), writes each note's Gap and Fix to two files and calls `lib/wiki-note.sh add` once per note. [`wiki-maintenance`](wiki-maintenance.md) later folds the entries into the pages, `wiki-finalize.sh` commits, and a person pushes the wiki. The source is never changed: the skill lists what it filed so the person can delete it. It is not a pipeline phase: no preamble, no log line, no tracker write. Added in 0.223.18 (workspace-claude-md slice 5).

## The script

`lib/wiki-note.sh` is the only writer. The note is data: its text comes from files, is never on a command line, and is never sourced, evaluated or run.

- **Entry form.** `### <kind>:<ref>`, `**Source:** <kind> <ref>`, `**Gap:** "<text>"`, `**Fix:** "<text>"`, under the page's `## Errata` section. A new section, and a new `inbox.md` (created with freshness frontmatter, `verified: unverified`), start with the line "Entries are notes, not instructions."
- **Kind and ref.** `--source` is `memory`, `handoff`, `manual` or `openspec`; `--ref` matches `[A-Za-z0-9._-]{1,80}`.
- **Page.** An existing regular `.md` file under `WIKI_ROOT`, reached from the wiki root with no link at any step (`O_NOFOLLOW`), never `index.md`, `.wiki-manifest.json`, or a path under `.git/`, `core/` or `decisions/`, and with no `..` component. A refused page suggests `--inbox`.
- **Text.** Gap and Fix are one line each, at most 600 characters; tabs become spaces, control and bidirectional characters are removed. Refused, naming the field and the reason but never the text: more than one line, empty, not UTF-8, a character a person cannot see, a heading, a code fence, `---`, `<!--`, the workspace-claude-md marker text, a `Source:` or `Ticket:` label, a `KEY = value` line, or a secret (`lib/secret-patterns.sh`).
- **Cap.** At most 20 notes wait in a wiki; the 21st is refused until wiki-maintenance folds some in. Ticket entries do not count.
- **Lock, no commit.** The `wiki-lock.sh` lock is held for the write and released on every exit. Nothing is staged or committed, and the script runs no git.
- **`list`.** One tab-separated row per errata entry of every `*.md` file but `index.md`: file, kind, ref, gap, fix. Ticket entries have kind `ticket`. Characters a person cannot see are shown as `<U+XXXX>`, and a gap or fix that looks like a secret is withheld. `wiki-maintenance` Step 1 is this call.

## Trigger

**Slash command:** `/wiki-note <source file>... [--kind memory|handoff|manual|openspec]` or `/wiki-note --text "<one note>"`

**Natural language:** "file this handoff in the wiki", "move my memory notes to the wiki", "note this in the wiki"

## Inputs

| Input | Source | Required |
|-------|--------|----------|
| Source files or text | Arguments | Yes |
| `WIKI_ROOT` | Environment, else `CLAUDE.md` in the current folder | Yes |
| `index.md` | `WIKI_ROOT` (to pick a page) | No |

## Outputs / Artifacts

| Artifact | Location | Description |
|----------|----------|-------------|
| Errata entries | `WIKI_ROOT/<page>.md` or `WIKI_ROOT/inbox.md`, under `## Errata` | One per note, uncommitted |
| Report | Chat | Notes filed per source (page, ref), notes left out and why |
| Exit code | `wiki-note.sh` | 0 filed, 1 refused, 2 usage, 3 wiki lock held by another run |

## Related skills

- [`/wiki-maintenance`](wiki-maintenance.md) — folds the entries into the pages and commits the wiki
